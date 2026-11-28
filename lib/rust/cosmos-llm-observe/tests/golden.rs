//! Golden files for the IRs: each has a JSON and a TrongoScript form, and
//! both must load into the same value.
//!
//! Regenerate the `.trongo` files from the `.json` ones with
//! `UPDATE_GOLDEN=1 cargo test --test golden`.

#![cfg(feature = "trongo")]

use std::fmt::Debug;
use std::fs;
use std::path::PathBuf;

use cosmos_llm_observe::trongo::{from_trongo, to_trongo};
use cosmos_llm_observe::{PayloadPolicy, RuleSet};
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;

fn path(rel: &str, ext: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(format!("{rel}.{ext}"))
}

/// JSON and trongo load to the same value, the value serializes back to the
/// JSON, and the trongo file is exactly the dump.
fn check<T>(rel: &str)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    let json: Value =
        serde_json::from_str(&fs::read_to_string(path(rel, "json")).unwrap()).unwrap();
    let from_json: T = serde_json::from_value(json.clone()).unwrap();
    assert_eq!(
        serde_json::to_value(&from_json).unwrap(),
        json,
        "{rel}: json round trip"
    );

    let dump = to_trongo(&from_json).unwrap();
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        fs::write(path(rel, "trongo"), &dump).unwrap();
    }
    let trongo_text = fs::read_to_string(path(rel, "trongo")).unwrap();
    let from_file: T = from_trongo(&trongo_text).unwrap();
    assert_eq!(from_json, from_file, "{rel}: trongo file differs from json");
    assert_eq!(
        trongo_text, dump,
        "{rel}: trongo file is stale; rerun with UPDATE_GOLDEN=1"
    );
}

#[test]
fn builtin_rules() {
    check::<RuleSet>("data/redaction_rules");
}

#[test]
fn payload_policy() {
    check::<PayloadPolicy>("tests/golden/payload_policy");
    let golden: PayloadPolicy =
        serde_json::from_str(include_str!("golden/payload_policy.json")).unwrap();
    assert_eq!(golden, PayloadPolicy::builtin());
}

/// Writes the JSON golden from `value` under `UPDATE_GOLDEN`, then checks
/// both files and that they hold `value`.
fn check_value<T>(rel: &str, value: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        let json = serde_json::to_string_pretty(value).unwrap() + "\n";
        fs::write(path(rel, "json"), json).unwrap();
    }
    check::<T>(rel);
    let from_json: T =
        serde_json::from_str(&fs::read_to_string(path(rel, "json")).unwrap()).unwrap();
    assert_eq!(&from_json, value, "{rel}: golden differs from the fixture");
}

mod export_irs {
    use super::check_value;
    use cosmos_llm_observe::export::{DeliveryState, DiffEntry};
    use cosmos_llm_observe::{
        Delivery, DropReason, Feedback, ObservationKind, Redactor, ShadowOutcome, TraceEvent,
    };
    use serde_json::json;

    #[test]
    fn trace_event() {
        let events = vec![
            TraceEvent::new(
                "run-1",
                0,
                ObservationKind::ModelCall,
                "run-1/1/turn/1",
                "text_delta",
                json!({"type": "text_delta", "text": "Looking at [REDACTED:local_path]"}),
            )
            .at(Some(1_795_789_845_123)),
            TraceEvent::new(
                "run-1",
                1,
                ObservationKind::Tool,
                "run-1/tool/call_1",
                "tool_call_ready",
                json!({"type": "tool_call_ready", "call_id": "call_1", "name": "mcp",
                       "input": "[REDACTED:tool_input:mcp]"}),
            ),
        ];
        check_value("tests/golden/trace_event", &events);
    }

    #[test]
    fn deliveries() {
        let d = vec![
            Delivery::Delivered { id: "a".into() },
            Delivery::Dropped {
                id: "b".into(),
                reason: DropReason::Rejected {
                    status: Some(400),
                    message: "invalid body".into(),
                },
            },
            Delivery::Dropped {
                id: "c".into(),
                reason: DropReason::RetriesExhausted {
                    status: 503,
                    attempts: 3,
                },
            },
            Delivery::Dropped {
                id: "d".into(),
                reason: DropReason::Io {
                    message: "disk full".into(),
                },
            },
        ];
        check_value("tests/golden/delivery", &d);
    }

    #[test]
    fn delivery_state() {
        let mut s = DeliveryState::new();
        s.attempt("a");
        s.settle(&Delivery::Delivered { id: "a".into() });
        s.attempt("b");
        s.attempt("b");
        s.settle(&Delivery::Dropped {
            id: "b".into(),
            reason: DropReason::Transport {
                message: "timeout".into(),
            },
        });
        check_value("tests/golden/delivery_state", &s);
    }

    #[test]
    fn feedback() {
        let f = Feedback::thumbs("run-1", false, Some("wrong file".into())).at(1_795_789_845_123);
        check_value("tests/golden/feedback", &f);
        check_value("tests/golden/feedback_label", &f.label());
        // The exported score carries a stable id.
        let batch = f.to_batch(&Redactor::builtin());
        assert_eq!(batch.events()[0].id, f.id());
    }

    #[test]
    fn shadow_outcome() {
        let outcomes: Vec<ShadowOutcome> = serde_json::from_value(json!([
            {"type": "matched"},
            {"type": "mismatch", "diff": [
                {"path": "/0/event_type", "primary": "text_delta", "candidate": "text"},
                {"path": "/1/body/extra", "candidate": true}
            ]},
            {"type": "render_failed", "side": "candidate", "message": "no mapping for score"}
        ]))
        .unwrap();
        let ShadowOutcome::Mismatch { diff } = &outcomes[1] else {
            panic!("expected a mismatch")
        };
        let _: &DiffEntry = &diff[0];
        check_value("tests/golden/shadow_outcome", &outcomes);
    }
}

#[cfg(feature = "agent")]
#[test]
fn transcript() {
    use cosmos_llm_observe::events::EventRedactor;
    use cosmos_llm_observe::transcript::{Transcript, TranscriptLine};
    use cosmos_llm_observe::PayloadPolicy;
    use cosmos_llm_tool::{AgentEvent, ToolOutcome};
    use serde_json::json;

    let mut t = Transcript::new(EventRedactor::new(
        cosmos_llm_observe::Redactor::builtin(),
        PayloadPolicy::builtin(),
    ))
    .for_run("run-1");
    t.user("Fix the test, then mail bob@example.com");
    for e in [
        AgentEvent::TurnStarted { turn: 1 },
        AgentEvent::ThinkingDelta {
            text: String::new(),
        },
        AgentEvent::ThinkingDelta {
            text: "Run it ".into(),
        },
        AgentEvent::ThinkingDelta {
            text: "first.".into(),
        },
        AgentEvent::TextDelta {
            text: "Running ".into(),
        },
        AgentEvent::TextDelta {
            text: "the tests.".into(),
        },
        AgentEvent::ToolCallStarted {
            call_id: "c1".into(),
            name: "bash".into(),
            origin: cosmos_llm_tool::ToolOrigin::Native,
        },
        AgentEvent::ToolCallReady {
            call_id: "c1".into(),
            name: "bash".into(),
            input: json!({"command": "cargo test"}),
            origin: cosmos_llm_tool::ToolOrigin::Native,
        },
        AgentEvent::ToolStarted {
            call_id: "c1".into(),
        },
        AgentEvent::ToolOutputDelta {
            call_id: "c1".into(),
            chunk: "running 3 tests".into(),
        },
        AgentEvent::ToolFinished {
            call_id: "c1".into(),
            result: ToolOutcome::text("test result: ok"),
        },
        AgentEvent::TurnFinished {
            turn: 1,
            stop: cosmos_llm_tool::TurnStop::ToolUse,
        },
    ] {
        t.push(&e);
    }
    let lines = t.lines();
    assert!(matches!(lines[0], TranscriptLine::Header { .. }));
    check_value("tests/golden/transcript", &lines);
}

mod record_irs {
    use super::check_value;
    use cosmos_llm_observe::objects::{ObjectStore, Sensitivity};
    use cosmos_llm_observe::record::{EvalRecord, RecordOutcome, RecordUsage};
    use cosmos_llm_observe::{Feedback, Redactor};
    use serde_json::json;

    fn record() -> EvalRecord {
        let store = ObjectStore::memory();
        EvalRecord::builder("run-1", Redactor::builtin())
            .input("question", json!("Summarize the notes for bob@example.com"))
            .freeze(
                "notes",
                &store,
                b"# Notes\nShip on Friday.\n",
                "text/markdown",
                Sensitivity::Internal,
            )
            .input_missing("attachment", "could not read /home/eve/report.pdf")
            .output("answer", json!("Ship on Friday."))
            .prompt_digest("3f2a9c0d1e2b4a5f")
            .model("claude-sonnet-4-5")
            .usage(RecordUsage::new(1200, 80).with_cost(Some(0.0042)))
            .outcome(RecordOutcome::Success)
            .traced()
            .feedback(&Feedback::thumbs(
                "run-1",
                true,
                Some("good, cc carol@example.com".into()),
            ))
            .build()
    }

    #[test]
    fn eval_record() {
        check_value("tests/golden/eval_record", &record());
    }

    #[test]
    fn object_ref() {
        let store = ObjectStore::memory();
        let r = Redactor::builtin();
        let refs = vec![
            store
                .put(
                    b"key sk-lf-0123456789abcdef0123",
                    "text/plain",
                    Sensitivity::Internal,
                    &r,
                )
                .unwrap(),
            store
                .put(
                    &[0x89, b'P', b'N', b'G'],
                    "image/png",
                    Sensitivity::Public,
                    &r,
                )
                .unwrap(),
        ];
        check_value("tests/golden/object_ref", &refs);
    }

    #[test]
    fn source_packet() {
        use cosmos_llm_observe::crystallize::{CrystallizeCaps, PacketRole, SourcePacket};
        let messages = vec![
            (
                PacketRole::User,
                "Rename the flag, then tell bob@example.com".to_owned(),
            ),
            (
                PacketRole::Tool,
                "call bash {\"command\":\"rg old_flag\"}".to_owned(),
            ),
            (PacketRole::Tool, "src/cli.rs:12: old_flag".to_owned()),
            (
                PacketRole::Assistant,
                "Renamed old_flag to new_flag in src/cli.rs.".to_owned(),
            ),
        ];
        let packet = SourcePacket::from_messages(
            "run-1",
            Some("Rename the flag"),
            Some("Renamed old_flag to new_flag."),
            &messages,
            CrystallizeCaps::new(3, 20),
            &Redactor::builtin(),
        );
        check_value("tests/golden/source_packet", &packet);
    }
}
