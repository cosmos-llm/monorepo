//! Replayable tool calls (-1136): refusal of anything not read-only,
//! per-call and total timeouts, recording from an outcome, and golden files.
//!
//! Regenerate the goldens with `UPDATE_GOLDEN=1 cargo test --test replay`.

#![cfg(feature = "async")]

use std::path::PathBuf;
use std::time::Duration;

use cosmos_llm_tool::replay::{
    refresh, DataPath, OutputMapping, Refusal, ReplayOptions, ReplayResult, ReplayStatus,
    ReplayableCall, TimeoutKind, Transform,
};
use cosmos_llm_tool::{Registry, ToolDefinition, ToolEffect};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::json;

fn registry() -> Registry {
    let mut reg = Registry::new();
    reg.register(
        ToolDefinition::new("repo_stats")
            .read_only(true)
            .handler(|p| Ok(json!({"repo": p["repo"], "stars": 42, "forks": 3}))),
    );
    // Returns JSON text, as many tools do.
    reg.register(ToolDefinition::new("issues").read_only(true).handler(|_| {
        Ok(json!(
            r#"{"items":[{"n":1,"title":"bug"},{"n":2,"title":"docs"}]}"#
        ))
    }));
    reg.register(
        ToolDefinition::new("slow")
            .read_only(true)
            .async_handler(|_| {
                Box::pin(async {
                    tokio::time::sleep(Duration::from_secs(60)).await;
                    Ok(json!("late"))
                })
            }),
    );
    reg.register(
        ToolDefinition::new("post_comment")
            .destructive(true)
            .handler(|_| Ok(json!("posted"))),
    );
    reg.register(ToolDefinition::new("unmarked").handler(|_| Ok(json!("?"))));
    reg.register(
        ToolDefinition::new("paid_search")
            .read_only(true)
            .billable(true)
            .handler(|_| Ok(json!(["hit"]))),
    );
    reg.register(
        ToolDefinition::new("broken")
            .read_only(true)
            .handler(|_| Err("upstream 503".into())),
    );
    reg
}

fn read_only(id: &str, tool: &str) -> ReplayableCall {
    ReplayableCall::new(id, tool, json!({"repo": "a/b"}), ToolEffect::ReadOnly)
}

#[tokio::test]
async fn a_mutating_tool_is_refused_and_never_runs() {
    let mut reg = registry();
    let ran = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let flag = ran.clone();
    reg.register(
        ToolDefinition::new("delete_all")
            .destructive(true)
            .handler(move |_| {
                flag.store(true, std::sync::atomic::Ordering::SeqCst);
                Ok(json!("gone"))
            }),
    );
    // Stored as read-only (say, by an older version of the tool), but the
    // tool as registered now is destructive.
    let calls = [
        read_only("a", "delete_all"),
        read_only("b", "post_comment"),
        read_only("c", "unmarked"),
        ReplayableCall::new("d", "repo_stats", json!({}), ToolEffect::Mutating),
        read_only("e", "no_such_tool"),
    ];
    let out = refresh(&calls, &reg, &ReplayOptions::new()).await;
    assert!(!ran.load(std::sync::atomic::Ordering::SeqCst));
    let refusals: Vec<_> = out
        .iter()
        .map(|r| match &r.status {
            ReplayStatus::Refused { refusal } => refusal.clone(),
            other => panic!("{}: {other:?}", r.id),
        })
        .collect();
    assert_eq!(
        refusals,
        [
            Refusal::NotReadOnly {
                effect: ToolEffect::Mutating
            },
            Refusal::NotReadOnly {
                effect: ToolEffect::Mutating
            },
            Refusal::NotReadOnly {
                effect: ToolEffect::Unknown
            },
            Refusal::NotReadOnly {
                effect: ToolEffect::Mutating
            },
            Refusal::UnknownTool {
                tool: "no_such_tool".into()
            },
        ]
    );
}

#[tokio::test]
async fn a_billable_tool_needs_permission() {
    let calls = [read_only("s", "paid_search")];
    let out = refresh(&calls, &registry(), &ReplayOptions::new()).await;
    assert_eq!(
        out[0].status,
        ReplayStatus::Refused {
            refusal: Refusal::Billable
        }
    );
    let out = refresh(
        &calls,
        &registry(),
        &ReplayOptions::new().allow_billable(true),
    )
    .await;
    assert_eq!(out[0].data(), Some(&json!(["hit"])));
}

#[tokio::test(start_paused = true)]
async fn a_timeout_on_one_source_leaves_the_others_refreshed() {
    let calls = [
        read_only("stats", "repo_stats").with_mapping(
            OutputMapping::new()
                .path(DataPath::new("/stars", "/value"))
                .transform(Transform::MetricSummary),
        ),
        read_only("slow", "slow"),
        read_only("issues", "issues")
            .with_mapping(OutputMapping::new().transform(Transform::CompactTable)),
        read_only("broken", "broken"),
    ];
    let out = refresh(
        &calls,
        &registry(),
        &ReplayOptions::new().per_call(Duration::from_secs(30)),
    )
    .await;
    let ids: Vec<_> = out.iter().map(|r| r.id.as_str()).collect();
    assert_eq!(ids, ["stats", "slow", "issues", "broken"]);
    assert_eq!(out[0].data().unwrap()["value"], 42);
    assert_eq!(
        out[1].status,
        ReplayStatus::TimedOut {
            limit: TimeoutKind::PerCall,
            after_ms: 30_000
        }
    );
    let table = out[2].data().unwrap();
    assert_eq!(table["count"], 2);
    assert_eq!(table["rows"][1], json!({"n": 2, "title": "docs"}));
    assert!(matches!(&out[3].status, ReplayStatus::Failed { message } if message.contains("503")));
}

#[tokio::test(start_paused = true)]
async fn the_total_limit_stops_what_is_still_running() {
    let calls = [read_only("slow", "slow"), read_only("stats", "repo_stats")];
    let out = refresh(
        &calls,
        &registry(),
        &ReplayOptions::new()
            .per_call(Duration::from_secs(90))
            .total(Duration::from_secs(10)),
    )
    .await;
    assert_eq!(
        out[0].status,
        ReplayStatus::TimedOut {
            limit: TimeoutKind::Total,
            after_ms: 10_000
        }
    );
    assert!(out[1].data().is_some());
}

#[cfg(feature = "agent")]
#[tokio::test]
async fn a_recorded_call_refreshes_to_the_same_shape() {
    use cosmos_llm_tool::ToolOutcome;

    let reg = registry();
    let tool = reg.get("repo_stats").unwrap();
    let mapping = OutputMapping::new()
        .path(DataPath::new("/stars", "/repo/stars"))
        .path(DataPath::new("/watchers", "/repo/watchers"));
    let outcome = ToolOutcome::text(r#"{"repo":"a/b","stars":40,"forks":3}"#);
    let rec =
        ReplayableCall::record("stats", tool, json!({"repo": "a/b"}), &outcome, mapping).unwrap();
    assert_eq!(rec.data, json!({"repo": {"stars": 40}}));
    assert_eq!(rec.missing_paths, ["/watchers"]);
    assert_eq!(rec.call.effect, ToolEffect::ReadOnly);

    let out = refresh(&[rec.call], &reg, &ReplayOptions::new()).await;
    assert_eq!(
        out[0].status,
        ReplayStatus::Refreshed {
            data: json!({"repo": {"stars": 42}}),
            missing_paths: vec!["/watchers".into()],
        }
    );

    let post = reg.get("post_comment").unwrap();
    assert_eq!(
        ReplayableCall::record("p", post, json!({}), &outcome, OutputMapping::new()).unwrap_err(),
        Refusal::NotReadOnly {
            effect: ToolEffect::Mutating
        }
    );
    assert_eq!(
        ReplayableCall::record(
            "e",
            tool,
            json!({}),
            &ToolOutcome::error("boom"),
            OutputMapping::new()
        )
        .unwrap_err(),
        Refusal::FailedOutcome
    );
}

fn golden_path(name: &str, ext: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/golden")
        .join(format!("{name}.{ext}"))
}

fn check<T>(name: &str, sample: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + std::fmt::Debug,
{
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        let j = serde_json::to_string_pretty(sample).unwrap();
        std::fs::write(golden_path(name, "json"), format!("{j}\n")).unwrap();
        #[cfg(feature = "trongo")]
        std::fs::write(
            golden_path(name, "trongo"),
            cosmos_llm_tool::trongo::to_trongo(sample).unwrap(),
        )
        .unwrap();
    }
    let src = std::fs::read_to_string(golden_path(name, "json")).unwrap();
    let from_json: T = serde_json::from_str(&src).unwrap();
    assert_eq!(&from_json, sample, "{name}.json");
    #[cfg(feature = "trongo")]
    {
        use cosmos_llm_tool::trongo::{from_trongo, to_trongo};
        let src = std::fs::read_to_string(golden_path(name, "trongo")).unwrap();
        let from_t: T = from_trongo(&src).unwrap();
        assert_eq!(&from_t, sample, "{name}.trongo");
        assert_eq!(
            to_trongo(sample).unwrap().trim(),
            src.trim(),
            "{name} stale"
        );
    }
}

#[test]
fn replayable_call_golden() {
    let calls = vec![
        read_only("stats", "repo_stats").with_mapping(
            OutputMapping::new()
                .path(DataPath::new("/stars", "/value"))
                .path(DataPath::new("/repo", "/label"))
                .transform(Transform::MetricSummary),
        ),
        ReplayableCall::new("issues", "issues", json!({}), ToolEffect::ReadOnly)
            .with_mapping(OutputMapping::new().transform(Transform::CompactTable)),
        ReplayableCall::new("raw", "repo_stats", json!(null), ToolEffect::ReadOnly),
    ];
    check("replayable_call", &calls);
}

#[test]
fn replay_result_golden() {
    let results: Vec<ReplayResult> = serde_json::from_value(json!([
        {"id": "stats", "status": {"type": "refreshed", "data": {"label": "a/b", "value": 42}}},
        {"id": "gone", "status": {"type": "refreshed", "data": {}, "missing_paths": ["/stars"]}},
        {"id": "post", "status": {"type": "refused",
         "refusal": {"type": "not_read_only", "effect": "mutating"}}},
        {"id": "paid", "status": {"type": "refused", "refusal": {"type": "billable"}}},
        {"id": "x", "status": {"type": "refused", "refusal": {"type": "unknown_tool", "tool": "x"}}},
        {"id": "m", "status": {"type": "refused", "refusal": {"type": "mapping",
         "error": {"type": "bad_pointer", "pointer": "stars"}}}},
        {"id": "slow", "status": {"type": "timed_out", "limit": "per_call", "after_ms": 30000}},
        {"id": "late", "status": {"type": "timed_out", "limit": "total", "after_ms": 120000}},
        {"id": "broken", "status": {"type": "failed", "message": "upstream 503"}},
    ]))
    .unwrap();
    check("replay_result", &results);
    let opts: ReplayOptions = serde_json::from_value(json!({"per_call_ms": 5000})).unwrap();
    assert_eq!(opts.total_ms, 120_000, "unset fields take the defaults");
}
