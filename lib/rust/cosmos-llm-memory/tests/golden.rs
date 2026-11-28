//! Golden files for the IRs: each has a JSON and a TrongoScript form, and
//! both must load into the same value.
//!
//! Regenerate both from the fixtures here with
//! `UPDATE_GOLDEN=1 cargo test --test golden`.

#![cfg(feature = "trongo")]

use std::fmt::Debug;
use std::fs;
use std::path::PathBuf;

use cosmos_llm_memory::trongo::{from_trongo, to_trongo};
use cosmos_llm_memory::{
    MemoryConfig, MemoryEntry, MemoryIndex, MemoryKind, MemorySnapshot, MemorySource, RenderOptions,
};
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;

fn path(rel: &str, ext: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(format!("tests/golden/{rel}.{ext}"))
}

/// Writes both goldens from `value` under `UPDATE_GOLDEN`. Then: the JSON
/// holds `value` and serializes back to itself, the trongo file loads to the
/// same value, and it is exactly the dump.
fn check<T>(rel: &str, value: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        let json = serde_json::to_string_pretty(value).unwrap() + "\n";
        fs::write(path(rel, "json"), json).unwrap();
        fs::write(path(rel, "trongo"), to_trongo(value).unwrap()).unwrap();
    }
    let json: Value =
        serde_json::from_str(&fs::read_to_string(path(rel, "json")).unwrap()).unwrap();
    let from_json: T = serde_json::from_value(json.clone()).unwrap();
    assert_eq!(&from_json, value, "{rel}: golden differs from the fixture");
    assert_eq!(
        serde_json::to_value(&from_json).unwrap(),
        json,
        "{rel}: json round trip"
    );

    let trongo_text = fs::read_to_string(path(rel, "trongo")).unwrap();
    let from_file: T = from_trongo(&trongo_text).unwrap();
    assert_eq!(from_json, from_file, "{rel}: trongo file differs from json");
    assert_eq!(
        trongo_text,
        to_trongo(&from_json).unwrap(),
        "{rel}: trongo file is stale; rerun with UPDATE_GOLDEN=1"
    );
}

fn entries() -> Vec<MemoryEntry> {
    let tabs = MemoryEntry::new(
        MemoryKind::Feedback,
        "Tabs, not spaces",
        "Indent with tabs.",
    )
    .with_description("indentation preference")
    .with_source(MemorySource::Llm)
    .touched(std::time::UNIX_EPOCH + std::time::Duration::from_millis(1_795_789_845_123));
    let claude = MemoryEntry::from_markdown(
        "staging-dashboard",
        include_str!("fixtures/claude_code/staging-dashboard.md"),
    )
    .unwrap();
    vec![tabs, claude]
}

#[test]
fn memory_entry() {
    check("memory_entry", &entries());
}

#[test]
fn memory_index() {
    check(
        "memory_index",
        &MemoryIndex::new(["feedback_tabs_not_spaces", "staging-dashboard"]),
    );
}

#[test]
fn memory_config() {
    check("memory_config", &MemoryConfig::default());
}

#[test]
fn render_options() {
    check(
        "render_options",
        &RenderOptions::with_order([MemoryKind::Profile, MemoryKind::Feedback, MemoryKind::Rule]),
    );
}

#[test]
fn memory_snapshot() {
    let mut snap = MemorySnapshot::new(entries(), MemoryIndex::new(["staging-dashboard"]));
    snap.warnings
        .push("weird.md: skipped, unknown type 'mood'".into());
    check("memory_snapshot", &snap);
}

#[cfg(feature = "extract")]
mod extract_irs {
    use super::check;
    use cosmos_llm_memory::extract::{ExtractionAttempt, ExtractionInput, MemoryEntryDraft};
    use cosmos_llm_memory::MemoryKind;
    use serde_json::json;

    fn drafts() -> Vec<MemoryEntryDraft> {
        vec![
            MemoryEntryDraft::new(
                MemoryKind::Feedback,
                "Short replies",
                "Keep replies brief",
                "The user wants short replies.",
            ),
            MemoryEntryDraft::new(
                MemoryKind::Reference,
                "PAY board",
                "",
                "Bugs are tracked on the Linear board PAY.",
            ),
        ]
    }

    #[test]
    fn memory_entry_draft() {
        check("memory_entry_draft", &drafts());
    }

    #[test]
    fn extraction_input() {
        let input = ExtractionInput::new("I lead the payments team.")
            .in_conversation("conv-1")
            .with_reply("Noted.");
        check("extraction_input", &input);
        // The key is a fixed recipe, so it is stable across runs and ports.
        let key = input.key().unwrap();
        assert_eq!(key.len(), 64);
        assert_eq!(key, input.clone().key().unwrap());
        assert_ne!(Some(key), input.in_conversation("conv-2").key());
    }

    #[test]
    fn extraction_attempt() {
        let attempts: Vec<ExtractionAttempt> = serde_json::from_value(json!([
            {"v": 1, "key": "ab12", "conversation_id": "conv-1", "mode": "propose",
             "user_preview": "thanks!", "status": "skipped", "reason": "already_extracted"},
            {"v": 1, "key": "cd34", "conversation_id": "conv-1", "mode": "write",
             "user_preview": "Please keep replies short.",
             "usage": {"prompt_tokens": 420, "completion_tokens": 38},
             "status": "succeeded", "proposed": serde_json::to_value(drafts()).unwrap(),
             "written": ["feedback_short_replies", "reference_pay_board"],
             "dropped": {"invalid": 1, "repeated": 0, "over_cap": 0, "known": 2}},
            {"v": 1, "mode": "propose", "user_preview": "Why does this fail?",
             "status": "failed", "failure": "truncated",
             "message": "the model's reply was cut off at the token limit (max_tokens 256)"}
        ]))
        .unwrap();
        check("extraction_attempt", &attempts);
    }
}

mod connector_irs {
    use super::check;
    use cosmos_llm_memory::connector::{
        plan, ArgHints, ConnectorTool, ExploreBudget, ExplorePlan, ExploreReport, Synthesized,
        ToolArgSynth,
    };
    use serde_json::json;

    fn tools() -> Vec<ConnectorTool> {
        vec![
            ConnectorTool::new("linear", "list_issues")
                .describe("Recent issues assigned to me")
                .schema(json!({"type": "object",
                    "properties": {"query": {"type": "string"}, "limit": {"type": "integer"}}}))
                .read_only(true),
            ConnectorTool::new("linear", "get_issue")
                .schema(json!({"type": "object",
                    "properties": {"issue_id": {"type": "string"}}, "required": ["issue_id"]}))
                .read_only(true),
            ConnectorTool::new("linear", "create_issue").read_only(false),
            ConnectorTool::new("slack", "list_channels").read_only(true),
            ConnectorTool::new("slack", "post_message"),
        ]
    }

    fn hints() -> ArgHints {
        ArgHints::new()
            .query("payments")
            .query("ledger")
            .limit(20)
            .since("2026-11-01")
            .value("workspace_id", "W1")
    }

    fn the_plan() -> ExplorePlan {
        plan(
            &tools(),
            &ExploreBudget::default(),
            &hints(),
            &["list", "recent"],
        )
    }

    #[test]
    fn connector_tool() {
        check("connector_tool", &tools());
    }

    #[test]
    fn arg_hints() {
        check("arg_hints", &hints());
    }

    #[test]
    fn explore_budget() {
        check("explore_budget", &ExploreBudget::default());
    }

    #[test]
    fn synthesized() {
        let both: Vec<Synthesized> = tools()[..2]
            .iter()
            .map(|t| ToolArgSynth::from_schema(&t.input_schema, &hints()))
            .collect();
        check("synthesized", &both);
    }

    #[test]
    fn explore_plan() {
        check("explore_plan", &the_plan());
    }

    #[test]
    fn explore_report() {
        let report: ExploreReport = serde_json::from_value(json!({
            "v": 1,
            "budget": ExploreBudget::default().chars_total(80),
            "sources": [{"server": "linear", "tool": "list_issues",
                         "args": {"query": "payments", "limit": 20},
                         "text": "PAY-1 Ledger migration\nPAY-2 Refund flow"},
                        {"server": "slack", "tool": "list_channels", "args": {},
                         "text": "#payments-eng #ledger-oncall", "truncated": true}],
            "chars_used": 68,
            "skipped": serde_json::to_value(the_plan().skipped).unwrap(),
            "unreached": [{"server": "linear", "tool": "list_issues", "reason": "char_budget"},
                          {"server": "drive", "reason": "server_budget"}],
            "failed": [{"server": "notion", "message": "tools/list: connection refused"}],
            "empty": 1,
            "off_domain": 0
        }))
        .unwrap();
        check("explore_report", &report);
    }
}

#[cfg(feature = "extract")]
mod distill_irs {
    use super::check;
    use cosmos_llm_memory::connector::ConnectorAttempt;
    use cosmos_llm_memory::distill::{Distillation, DraftSource, FeedbackNote, RuleDraft};
    use cosmos_llm_observe::Verdict;
    use serde_json::json;

    fn notes() -> Vec<FeedbackNote> {
        vec![
            FeedbackNote::new("n1", "The hero still says lorem ipsum.")
                .with_verdict(Verdict::Negative),
            FeedbackNote::new("n2", "Make THIS button green."),
        ]
    }

    fn drafts() -> Vec<RuleDraft> {
        vec![
            RuleDraft::new(
                "No placeholder text ships",
                "No lorem ipsum or TODO copy anywhere in the output.",
                "lint",
                DraftSource::Llm,
            )
            .from_notes(["n1"]),
            RuleDraft::new(
                "Charts need axis labels.",
                "Verify future artifacts satisfy: Charts need axis labels.",
                "self-check scorecard",
                DraftSource::Heuristic,
            )
            .from_notes(["n3"]),
        ]
    }

    #[test]
    fn feedback_note() {
        check("feedback_note", &notes());
    }

    #[test]
    fn rule_draft() {
        check("rule_draft", &drafts());
    }

    #[test]
    fn distillation() {
        let ds: Vec<Distillation> = serde_json::from_value(json!([
            {"v": 1, "drafts": serde_json::to_value(drafts()).unwrap(),
             "model": {"status": "succeeded", "drafts": 1, "invalid": 0},
             "usage": {"prompt_tokens": 310, "completion_tokens": 64},
             "one_off": ["n2"], "known": 0, "over_cap": 0},
            {"v": 1, "drafts": serde_json::to_value(&drafts()[1..]).unwrap(),
             "model": {"status": "failed", "failure": "truncated",
                       "message": "the model's reply was cut off at the token limit (max_tokens 256)"},
             "notes_dropped": ["n25"], "known": 1, "over_cap": 0}
        ]))
        .unwrap();
        check("distillation", &ds);
    }

    #[test]
    fn connector_attempt() {
        let a: Vec<ConnectorAttempt> = serde_json::from_value(json!([
            {"v": 1, "mode": "propose", "sources": 0, "status": "skipped", "reason": "no_sources"},
            {"v": 1, "mode": "write", "sources": 2, "status": "succeeded",
             "proposed": [{"type": "reference", "name": "PAY board",
                           "body": "Payments issues live on the Linear board PAY."}],
             "written": ["reference_pay_board"],
             "dropped": {"invalid": 0, "repeated": 0, "over_cap": 0, "known": 1}}
        ]))
        .unwrap();
        check("connector_attempt", &a);
    }
}
