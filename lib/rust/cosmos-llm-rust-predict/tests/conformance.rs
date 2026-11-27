#![cfg(feature = "client")]

//! Conformance runs against a mock model that replies with a scripted
//! transcript per example, and the health marks they write.

use std::sync::Arc;
use std::time::Duration;

use cosmos_llm::{HealthSource, ModelHealth};
use cosmos_llm_adapter::tagged::{TagSpec, TaggedEvent, TaggedGrammar};
use cosmos_llm_adapter::Message;
use cosmos_llm_evaluate::conformance::{
    DegradedReason, FailedReason, Observation, Outcome, ResultState,
};
use cosmos_llm_evaluate::panel::{JudgeSpec, Panel};
use cosmos_llm_evaluate::ratchet::DailyStat;
use cosmos_llm_example::Example;
use cosmos_llm_predict::conformance::{record_health, Conformance, Protocol};
use cosmos_llm_predict::{CallOptions, Completion, LanguageModel, PredictError};
use futures_util::future::BoxFuture;
use serde_json::{json, Map, Value};

/// Replies with the last message's text; `FAIL` fails the call.
struct Echo;

impl LanguageModel for Echo {
    fn complete<'a>(
        &'a self,
        messages: &'a [Message],
        _options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Completion, PredictError>> {
        let text = messages
            .last()
            .map(|m| m.content.clone())
            .unwrap_or_default();
        Box::pin(async move {
            if text == "FAIL" {
                return Err(PredictError::Model("503 from upstream".into()));
            }
            Ok(Completion {
                text,
                usage: None,
                finish_reason: Some("stop".to_owned()),
            })
        })
    }

    fn identity(&self) -> String {
        "echo".to_owned()
    }
}

fn panel() -> Panel {
    Panel::new(vec![
        JudgeSpec::new("designer", 0.0),
        JudgeSpec::new("critic", 0.6),
        JudgeSpec::new("copy", 0.4),
    ])
}

fn render(inputs: &Map<String, Value>) -> Vec<Message> {
    vec![
        Message::system("Run the whole panel in one reply."),
        Message::user(inputs["reply"].as_str().unwrap_or_default()),
    ]
}

const DESIGNER: &str =
    r#"<PANELIST role="designer"><ARTIFACT mime="text/html"><h1>Hi</h1></ARTIFACT></PANELIST>"#;
const SHIP: &str =
    r#"<SHIP round="1" status="shipped"><ARTIFACT mime="text/html"><h1>Hi</h1></ARTIFACT></SHIP>"#;

fn run(panelists: &str, composite: &str, tail: &str) -> String {
    format!(
        r#"<CRITIQUE_RUN scale="10"><ROUND n="1">{DESIGNER}{panelists}<ROUND_END n="1" composite="{composite}" must_fix="0" decision="ship"></ROUND_END></ROUND>{tail}</CRITIQUE_RUN>"#
    )
}

const BOTH: &str =
    r#"<PANELIST role="critic" score="9"></PANELIST><PANELIST role="copy" score="8"></PANELIST>"#;

fn clean() -> String {
    run(BOTH, "8.6", SHIP)
}

fn devset(replies: &[String]) -> Vec<Example> {
    replies
        .iter()
        .map(|r| {
            Example::from_value(json!({ "reply": r }))
                .unwrap()
                .with_inputs(["reply"])
        })
        .collect()
}

fn protocol() -> Protocol {
    Protocol::critique(panel(), render)
}

#[test]
fn a_clean_critique_reply_ships() {
    let seen = protocol().observe(&clean());
    assert_eq!(seen, Observation::complete());
}

#[test]
fn one_warning_after_a_clean_result_is_degraded_not_shipped() {
    // A second SHIP after the accepted one: the parser skips it with a
    // warning, and the whole stream is drained before deciding.
    let reply = run(BOTH, "8.6", &format!("{SHIP}{SHIP}"));
    let seen = protocol().observe(&reply);
    assert_eq!(seen.result, ResultState::Complete);
    assert_eq!(seen.warnings.len(), 1, "{seen:?}");
    let outcome = cosmos_llm_evaluate::conformance::classify(&seen);
    assert!(
        matches!(
            outcome,
            Outcome::Degraded {
                reason: DegradedReason::Warning,
                ..
            }
        ),
        "{outcome:?}"
    );
}

#[test]
fn host_warnings_and_missing_roles_count() {
    // The claimed composite is off: a host-side warning.
    let seen = protocol().observe(&run(BOTH, "9.9", SHIP));
    assert!(seen.warnings[0].contains("composite_mismatch"), "{seen:?}");

    // Copy never reported in the shipped round.
    let critic_only = r#"<PANELIST role="critic" score="9"></PANELIST>"#;
    let seen = protocol().observe(&run(critic_only, "9", SHIP));
    assert!(seen.warnings.is_empty(), "{seen:?}");
    assert_eq!(
        seen.result,
        ResultState::Incomplete {
            missing: vec!["copy".to_owned()]
        }
    );
}

#[tokio::test]
async fn a_run_classifies_every_example_in_devset_order() {
    let replies = vec![
        clean(),
        run(BOTH, "8.6", &format!("{SHIP}{SHIP}")),
        run(
            r#"<PANELIST role="critic" score="9"></PANELIST>"#,
            "9",
            SHIP,
        ),
        run(BOTH, "8.6", ""),
        r#"<CRITIQUE_RUN scale="10"><ROUND n="1"></PANELIST></ROUND></CRITIQUE_RUN>"#.to_owned(),
        "FAIL".to_owned(),
        clean(),
    ];
    let report = Conformance::new(protocol(), Arc::new(Echo))
        .options(CallOptions {
            model: Some("mock-model".to_owned()),
            ..CallOptions::default()
        })
        .concurrency(3)
        .run(&devset(&replies))
        .await;

    assert_eq!(report.model, "mock-model");
    assert_eq!(report.module, "critique");
    let reasons: Vec<&str> = report.rows.iter().map(|r| r.outcome.reason()).collect();
    assert_eq!(
        reasons,
        [
            "shipped",
            "warning",
            "incomplete_result",
            "no_result",
            "parse_error",
            "error",
            "shipped"
        ]
    );
    assert!(matches!(
        report.rows[5].outcome,
        Outcome::Failed {
            reason: FailedReason::Error,
            ref detail
        } if detail.contains("503")
    ));
    assert_eq!(
        (report.shipped(), report.degraded(), report.failed()),
        (2, 3, 2)
    );
    assert_eq!(report.clean(), 5);
    assert_eq!(
        DailyStat::from_report("2026-11-27", &report),
        DailyStat::new("2026-11-27", 7, 2, 5)
    );
}

#[tokio::test]
async fn a_degraded_run_marks_the_model_and_a_failed_call_does_not() {
    let health = ModelHealth::new().with_clock(|| 1_000);
    let ttl = Duration::from_secs(3600);

    let failing = Conformance::new(protocol(), Arc::new(Echo))
        .model_id("model-a")
        .run(&devset(&["FAIL".to_owned(), clean()]))
        .await;
    assert!(record_health(&health, &failing, ttl).is_none());
    assert!(!health.is_degraded("model-a"));

    let report = Conformance::new(protocol(), Arc::new(Echo))
        .model_id("model-a")
        .run(&devset(&[
            clean(),
            run(BOTH, "8.6", &format!("{SHIP}{SHIP}")),
        ]))
        .await;
    let mark = record_health(&health, &report, ttl).unwrap();
    assert_eq!(mark.source, HealthSource::Conformance);
    assert_eq!(mark.reason, "warning");
    assert!(mark.detail.contains("SHIP"), "{mark:?}");
    assert_eq!(mark.expires_at_ms, 3_601_000);
    assert_eq!(
        health.first_healthy(&["model-a", "model-b"]),
        Some("model-b")
    );
}

#[tokio::test]
async fn a_custom_protocol_reads_its_own_result() {
    let grammar = TaggedGrammar::new(["answer"]).with_tag(TagSpec::text("answer"));
    let protocol = Protocol::new("answer", grammar, render, |events: &[TaggedEvent]| {
        let done = events
            .iter()
            .any(|e| matches!(e, TaggedEvent::Close { tag, .. } if tag == "answer"));
        if done {
            Observation::complete()
        } else {
            Observation::default()
        }
    });
    let report = Conformance::new(protocol, Arc::new(Echo))
        .run(&devset(&[
            "<answer>4</answer>".to_owned(),
            "four".to_owned(),
        ]))
        .await;
    assert_eq!(report.model, "echo");
    assert_eq!(report.shipped(), 1);
    assert!(matches!(
        report.rows[1].outcome,
        Outcome::Failed {
            reason: FailedReason::NoResult,
            ..
        }
    ));
}
