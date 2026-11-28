//! Eval records: frozen bodies, redaction, completeness.

use cosmos_llm_observe::objects::{ObjectStore, Sensitivity};
use cosmos_llm_observe::record::{EvalRecord, Reason, RecordOutcome, RecordValue};
use cosmos_llm_observe::Redactor;
use serde_json::json;

fn scratch(name: &str) -> std::path::PathBuf {
    let dir =
        std::env::temp_dir().join(format!("cosmos-llm-observe-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn overwriting_an_input_file_does_not_change_the_referenced_bytes() {
    let dir = scratch("freeze");
    let store = ObjectStore::disk(dir.join("objects")).unwrap();
    let file = dir.join("brief.md");
    std::fs::write(&file, "Version one, for bob@example.com").unwrap();

    let record = EvalRecord::builder("run-1", Redactor::builtin())
        .freeze_file(
            "brief",
            &store,
            &file,
            "text/markdown",
            Sensitivity::Internal,
        )
        .build();
    std::fs::write(&file, "Version two").unwrap();

    let RecordValue::Object(object) = &record.inputs()["brief"] else {
        panic!("expected an object reference");
    };
    assert_eq!(
        store.get_text(object).unwrap().as_deref(),
        Some("Version one, for [REDACTED:email]")
    );
    assert!(object.redacted);
    assert_eq!(object.storage, "disk");
    assert_eq!(
        object.size,
        "Version one, for [REDACTED:email]".len() as u64
    );

    // Freezing the new contents gives a different reference; the old body
    // is still there.
    let again = store
        .freeze_file(
            &file,
            "text/markdown",
            Sensitivity::Internal,
            &Redactor::builtin(),
        )
        .unwrap();
    assert_ne!(again.sha256, object.sha256);
    assert!(store.get(object).unwrap().is_some());
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_file_that_cannot_be_frozen_makes_the_snapshot_incomplete() {
    let dir = scratch("missing");
    let store = ObjectStore::memory();
    let record = EvalRecord::builder("run-1", Redactor::builtin())
        .freeze_file(
            "brief",
            &store,
            dir.join("nope.md"),
            "text/markdown",
            Sensitivity::Internal,
        )
        .prompt_digest("d")
        .model("m")
        .outcome(RecordOutcome::Success)
        .traced()
        .build();
    assert_eq!(record.completeness(), [Reason::SnapshotIncomplete]);
    assert!(matches!(
        record.inputs()["brief"],
        RecordValue::Missing { .. }
    ));
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_run_without_a_prompt_digest_is_prompt_identity_missing() {
    let record = EvalRecord::builder("run-1", Redactor::builtin())
        .model("m")
        .outcome(RecordOutcome::Success)
        .traced()
        .build();
    assert_eq!(record.completeness(), [Reason::PromptIdentityMissing]);
}

#[test]
fn records_round_trip_through_json() {
    let record = EvalRecord::builder("run-1", Redactor::builtin())
        .input("q", json!({"to": "bob@example.com", "n": 2}))
        .build();
    let text = serde_json::to_string(&record).unwrap();
    assert!(!text.contains("bob@example.com"));
    let back: EvalRecord = serde_json::from_str(&text).unwrap();
    assert_eq!(back, record);
}

#[cfg(feature = "agent")]
mod from_events {
    use super::*;
    use cosmos_llm_observe::recorder::EvalRecorder;
    use cosmos_llm_tool::{AgentEvent, Completion, RunVerdict, ToolOrigin, ToolOutcome};

    #[test]
    fn tool_payloads_never_reach_the_record() {
        let mut rec = EvalRecorder::new("run-2", Redactor::builtin());
        rec.builder(|b| b.prompt_digest("d").model("m"));
        for e in [
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::ToolCallReady {
                call_id: "c1".into(),
                name: "read".into(),
                input: json!({"path": "secret.txt"}),
                origin: ToolOrigin::Native,
            },
            AgentEvent::ToolFinished {
                call_id: "c1".into(),
                result: ToolOutcome::text("password=hunter2"),
            },
            AgentEvent::TurnStarted { turn: 2 },
            AgentEvent::TextDelta {
                text: "Done; mailed bob@".into(),
            },
            AgentEvent::TextDelta {
                text: "example.com".into(),
            },
            AgentEvent::RunVerdict {
                verdict: RunVerdict::new(Completion::Done, None),
            },
        ] {
            rec.push(&e);
        }
        let record = rec.finish();
        let text = serde_json::to_string(&record).unwrap();
        assert!(!text.contains("hunter2"));
        assert!(!text.contains("secret.txt"));
        assert_eq!(record.outputs()["answer"], "Done; mailed [REDACTED:email]");
        assert!(record.is_complete());
    }
}
