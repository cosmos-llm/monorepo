//! The AG-UI encoder (-1135): a golden run, one of every `AgentEvent`
//! variant, `seq` and resume, retries, interrupts and redaction.
//!
//! Regenerate the golden with `UPDATE_GOLDEN=1 cargo test --test ag_ui`, then
//! read the diff.

use std::collections::BTreeSet;
use std::path::PathBuf;

use cosmos_llm_agent_core::ag_ui::{frames_after, AgUiEncoder, AgUiFrame, AgUiKind, RunOutcome};
use cosmos_llm_agent_core::trongo::{from_trongo, to_trongo};
use cosmos_llm_observe::events::EventRedactor;
use cosmos_llm_observe::{PayloadPolicy, Redactor};
use cosmos_llm_tool::AgentEvent;
use serde_json::{json, Value};

fn events(v: Value) -> Vec<AgentEvent> {
    serde_json::from_value(v).unwrap()
}

fn usage(n: u64) -> Value {
    json!({"prompt_tokens": n, "completion_tokens": 5, "total_tokens": n + 5,
           "cache_read_tokens": 0, "cache_write_tokens": 0, "reasoning_tokens": 0, "steps": 1})
}

fn timeline() -> Value {
    json!({"schema_version": 1, "marks": {"run_start": 0, "run_end": 3_205_000},
           "last_phase": "finalize", "last_event_us": 3_205_000})
}

/// A two-turn run: think, talk, call a tool behind an approval, ask the user
/// a question, answer.
fn recorded_run() -> Vec<AgentEvent> {
    events(json!([
        {"type": "turn_started", "turn": 1},
        {"type": "thinking_delta", "text": "Need the file."},
        {"type": "text_delta", "text": "Let me "},
        {"type": "text_delta", "text": "look."},
        {"type": "tool_call_started", "call_id": "call_1", "name": "write"},
        {"type": "tool_call_args_delta", "call_id": "call_1", "delta": "{\"file_path\":\"a.md\""},
        {"type": "tool_call_target", "call_id": "call_1", "path": "a.md"},
        {"type": "tool_call_args_delta", "call_id": "call_1", "delta": ",\"content\":\"hi\"}"},
        {"type": "tool_call_ready", "call_id": "call_1", "name": "write",
         "input": {"file_path": "a.md", "content": "hi"}},
        {"type": "approval_requested", "request": {"call_id": "call_1", "tool": "write",
         "input": {"file_path": "a.md", "content": "hi"}, "hints": {"destructive": true}}},
        {"type": "approval_resolved", "call_id": "call_1", "decision": {"type": "allow"}},
        {"type": "tool_started", "call_id": "call_1"},
        {"type": "tool_output_delta", "call_id": "call_1", "chunk": "writing"},
        {"type": "tool_finished", "call_id": "call_1", "result": {
            "content": [{"type": "text", "text": "wrote a.md"}], "is_error": false,
            "display": {"path": "a.md"}}},
        {"type": "usage", "turn": usage(10), "total": usage(10)},
        {"type": "turn_finished", "turn": 1, "stop": {"type": "tool_use"}},
        {"type": "turn_started", "turn": 2},
        {"type": "tool_call_started", "call_id": "call_2", "name": "ask_user"},
        {"type": "tool_call_ready", "call_id": "call_2", "name": "ask_user",
         "input": {"prompt": "Which palette?"}},
        {"type": "input_requested", "request": {"id": "call_2", "kind": "choice",
         "prompt": "Which palette?", "schema": {"type": "string", "enum": ["dusk", "neon"]},
         "scope": "conversation", "on_timeout": "abort"}},
        {"type": "input_resolved", "request_id": "call_2",
         "response": {"values": "dusk", "responded_by": "user"}},
        {"type": "tool_finished", "call_id": "call_2", "result": {
            "content": [{"type": "text", "text": "dusk"}], "is_error": false}},
        {"type": "input_delivered", "text": "and make it short"},
        {"type": "text_delta", "text": "Done."},
        {"type": "usage", "turn": usage(20), "total": usage(30)},
        {"type": "turn_finished", "turn": 2, "stop": {"type": "end_turn"}},
        {"type": "run_verdict", "verdict": {"completion": {"type": "done"}}},
        {"type": "timeline", "timeline": timeline()},
    ]))
}

fn golden(ext: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/golden")
        .join(format!("ag_ui_run.{ext}"))
}

#[test]
fn recorded_run_matches_the_golden() {
    let frames = AgUiEncoder::new("thread-1", "run-1").encode_all(&recorded_run());
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        let j = serde_json::to_string_pretty(&frames).unwrap();
        std::fs::write(golden("json"), format!("{j}\n")).unwrap();
        std::fs::write(golden("trongo"), to_trongo(&frames).unwrap()).unwrap();
    }
    let json_src = std::fs::read_to_string(golden("json")).unwrap();
    let from_json: Vec<AgUiFrame> = serde_json::from_str(&json_src).unwrap();
    assert_eq!(from_json, frames, "JSON golden differs");
    assert_eq!(
        serde_json::to_value(&from_json).unwrap(),
        serde_json::from_str::<Value>(&json_src).unwrap(),
        "JSON round trip"
    );
    let trongo_src = std::fs::read_to_string(golden("trongo")).unwrap();
    let from_t: Vec<AgUiFrame> = from_trongo(&trongo_src).unwrap();
    assert_eq!(from_t, frames, "trongo golden differs");
    assert_eq!(to_trongo(&frames).unwrap().trim(), trongo_src.trim());
}

#[test]
fn recorded_run_is_well_bracketed() {
    let frames = AgUiEncoder::new("t", "r").encode_all(&recorded_run());
    let mut open_msgs = BTreeSet::new();
    let mut open_calls = BTreeSet::new();
    let mut ended_calls = BTreeSet::new();
    let mut step: Option<String> = None;
    for f in &frames {
        let e = serde_json::to_value(&f.event).unwrap();
        let id = |k: &str| e[k].as_str().unwrap().to_owned();
        match e["type"].as_str().unwrap() {
            "TEXT_MESSAGE_START" | "REASONING_MESSAGE_START" => {
                assert!(open_msgs.insert(id("messageId")))
            }
            "TEXT_MESSAGE_CONTENT" | "REASONING_MESSAGE_CONTENT" => {
                assert!(open_msgs.contains(&id("messageId")));
                assert!(!e["delta"].as_str().unwrap().is_empty());
            }
            "TEXT_MESSAGE_END" | "REASONING_MESSAGE_END" => {
                assert!(open_msgs.remove(&id("messageId")))
            }
            "TOOL_CALL_START" => assert!(open_calls.insert(id("toolCallId"))),
            "TOOL_CALL_ARGS" => assert!(open_calls.contains(&id("toolCallId"))),
            "TOOL_CALL_END" => {
                assert!(open_calls.remove(&id("toolCallId")));
                ended_calls.insert(id("toolCallId"));
            }
            "TOOL_CALL_RESULT" => assert!(ended_calls.contains(&id("toolCallId"))),
            "STEP_STARTED" => {
                assert!(step.is_none());
                step = Some(id("stepName"));
            }
            "STEP_FINISHED" => assert_eq!(step.take(), Some(id("stepName"))),
            _ => {}
        }
    }
    assert!(open_msgs.is_empty() && open_calls.is_empty() && step.is_none());
    // The streamed arguments are not sent a second time.
    let args: Vec<_> = frames
        .iter()
        .filter_map(|f| match &f.event.kind {
            AgUiKind::ToolCallArgs {
                tool_call_id,
                delta,
            } if tool_call_id == "call_1" => Some(delta.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(args.concat(), r#"{"file_path":"a.md","content":"hi"}"#);
    match &frames.last().unwrap().event.kind {
        AgUiKind::RunFinished {
            outcome,
            usage,
            result,
            ..
        } => {
            assert!(matches!(outcome, Some(RunOutcome::Success { .. })));
            assert_eq!(usage.as_ref().unwrap()[0].input_tokens, Some(30));
            assert!(result.as_ref().unwrap().get("verdict").is_some());
        }
        other => panic!("last frame is {other:?}"),
    }
}

#[test]
fn seq_rises_by_one_and_resume_replays_the_rest() {
    let frames = AgUiEncoder::new("t", "r").encode_all(&recorded_run());
    for (i, f) in frames.iter().enumerate() {
        assert_eq!(f.seq, i as u64 + 1);
    }
    for n in [0, 1, 7, frames.len() as u64 - 1, frames.len() as u64] {
        let rest = frames_after(&frames, n);
        assert_eq!(rest.len() as u64, frames.len() as u64 - n);
        if let Some(first) = rest.first() {
            assert_eq!(first.seq, n + 1);
        }
    }
    let sse = frames[0].to_sse();
    assert!(
        sse.starts_with("id: 1\ndata: {\"type\":\"RUN_STARTED\""),
        "{sse}"
    );
    assert!(sse.contains("\"protocolVersion\":\"1.0\""));
}

/// One sample of every `AgentEvent` variant.
fn every_variant() -> Vec<AgentEvent> {
    events(json!([
        {"type": "turn_started", "turn": 1},
        {"type": "text_delta", "text": "t"},
        {"type": "thinking_delta", "text": "r"},
        {"type": "thinking_tokens", "tokens": 150},
        {"type": "tool_call_started", "call_id": "c1", "name": "edit"},
        {"type": "tool_call_args_delta", "call_id": "c1", "delta": "{"},
        {"type": "tool_call_ready", "call_id": "c1", "name": "edit", "input": {}},
        {"type": "tool_call_target", "call_id": "c1", "path": "src/main.rs"},
        {"type": "tool_in_flight", "call_id": "ws_1", "name": "web_search",
         "origin": {"type": "backend", "id": "codex"}},
        {"type": "approval_requested", "request": {"call_id": "c1", "tool": "edit", "input": {}}},
        {"type": "approval_resolved", "call_id": "c1", "decision": {"type": "allow"}},
        {"type": "input_requested", "request": {"id": "q1", "kind": "form", "prompt": "Name?"}},
        {"type": "input_resolved", "request_id": "q1",
         "response": {"values": "x", "responded_by": "user"}},
        {"type": "input_failed", "request_id": "q2", "error": {"type": "timed_out", "after_ms": 30000}},
        {"type": "tool_started", "call_id": "c1"},
        {"type": "tool_output_delta", "call_id": "c1", "chunk": "compiling"},
        {"type": "tool_finished", "call_id": "c1", "result": {"content": [{"type": "text", "text": "ok"}]}},
        {"type": "input_delivered", "text": "also docs"},
        {"type": "usage", "turn": usage(1), "total": usage(1)},
        {"type": "loop_warned", "detection": {"trigger": "repeated_failure", "action": "warn",
         "count": 4, "tool": "bash", "call": "bash: cargo test"}},
        {"type": "loop_halted", "detection": {"trigger": "consecutive_failures", "action": "halt",
         "count": 10, "tool": "edit", "call": "edit: x"}},
        {"type": "stream_warning", "warning": {"kind": "fabricated_role_marker", "detail": "d"}},
        {"type": "marker", "marker": {"name": "cosmos-done", "attrs": {}, "authenticated": true, "offset": 9}},
        {"type": "deadline_reached", "hit": {"kind": "idle", "limit_ms": 60000}},
        {"type": "turn_finished", "turn": 1, "stop": {"type": "end_turn"}},
        {"type": "error", "message": "rate limited", "retryable": true},
        {"type": "retry_decided", "attempt": 1, "decision": {"type": "stop", "reason": "user_visible_output_seen"}},
        {"type": "run_verdict", "verdict": {"completion": {"type": "done"}}},
        {"type": "timeline", "timeline": timeline()},
        {"type": "raw", "source": "codex", "value": {"type": "item.completed"}},
        {"type": "session_reseeded", "backend": "claude", "reasons": ["resume_rejected"]},
    ]))
}

/// The variant names declared in `AgentEvent`, read from its source, so a
/// new variant fails this test until it has a sample (and an explicit arm).
fn declared_variants() -> BTreeSet<String> {
    let src = std::fs::read_to_string(
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../cosmos-llm-rust-tool/src/events.rs"),
    )
    .unwrap();
    let body = &src[src.find("pub enum AgentEvent {").unwrap()..];
    let body = &body[..body.find("\n}\n").unwrap()];
    body.lines()
        .filter_map(|l| {
            let name = l.strip_prefix("    ")?;
            let first = name.chars().next()?;
            if !first.is_ascii_uppercase() {
                return None;
            }
            let ident: String = name
                .chars()
                .take_while(char::is_ascii_alphanumeric)
                .collect();
            let mut snake = String::new();
            for (i, c) in ident.chars().enumerate() {
                if c.is_ascii_uppercase() {
                    if i > 0 {
                        snake.push('_');
                    }
                    snake.push(c.to_ascii_lowercase());
                } else {
                    snake.push(c);
                }
            }
            Some(snake)
        })
        .collect()
}

#[test]
fn every_variant_is_encoded_and_none_is_dropped() {
    let samples = every_variant();
    let sampled: BTreeSet<String> = samples
        .iter()
        .map(|e| {
            serde_json::to_value(e).unwrap()["type"]
                .as_str()
                .unwrap()
                .to_owned()
        })
        .collect();
    assert_eq!(
        sampled,
        declared_variants(),
        "sample every AgentEvent variant"
    );

    // Events the encoder keeps as CUSTOM, by design; all others map to a
    // native AG-UI type.
    let custom: BTreeSet<&str> = [
        "thinking_tokens",
        "tool_call_target",
        "tool_started",
        "tool_output_delta",
        "usage",
        "loop_warned",
        "loop_halted",
        "stream_warning",
        "marker",
        "deadline_reached",
        "error",
        "retry_decided",
        "run_verdict",
        "timeline",
        "session_reseeded",
    ]
    .into();

    let mut enc = AgUiEncoder::new("t", "r");
    for e in &samples {
        let v = serde_json::to_value(e).unwrap();
        let ty = v["type"].as_str().unwrap();
        let frames = enc.encode(e);
        let kinds: Vec<_> = frames.iter().map(|f| f.event.type_name()).collect();
        let customs: Vec<_> = frames
            .iter()
            .filter_map(|f| match &f.event.kind {
                AgUiKind::Custom { name, value } => Some((name.clone(), value.clone())),
                _ => None,
            })
            .collect();
        if custom.contains(ty) {
            assert_eq!(customs, [(format!("cosmos.{ty}"), v.clone())], "{ty}");
        } else {
            assert!(customs.is_empty(), "{ty} fell back to CUSTOM: {kinds:?}");
            assert!(
                kinds.iter().any(|k| k != "RUN_STARTED"),
                "{ty} produced nothing: {kinds:?}"
            );
        }
    }
    let last = enc.finish();
    assert_eq!(
        last.last().unwrap().event.type_name(),
        "RUN_ERROR",
        "the error was not recovered"
    );
    assert!(enc.finish().is_empty(), "finish is idempotent");
}

#[test]
fn a_retried_error_is_not_the_run_error() {
    let run = events(json!([
        {"type": "turn_started", "turn": 1},
        {"type": "error", "message": "overloaded", "retryable": true},
        {"type": "timeline", "timeline": timeline()},
        {"type": "retry_decided", "attempt": 1, "decision": {"type": "retry", "delay_ms": 10}},
        {"type": "turn_started", "turn": 1},
        {"type": "text_delta", "text": "ok"},
        {"type": "turn_finished", "turn": 1, "stop": {"type": "end_turn"}},
        {"type": "timeline", "timeline": timeline()},
    ]));
    let frames = AgUiEncoder::new("t", "r").encode_all(&run);
    let steps: Vec<_> = frames
        .iter()
        .filter_map(|f| match &f.event.kind {
            AgUiKind::StepStarted { step_name } => Some(step_name.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(steps, ["turn 1", "attempt 2 turn 1"]);
    assert_eq!(frames.last().unwrap().event.type_name(), "RUN_FINISHED");

    let failed = events(json!([
        {"type": "error", "message": "bad key", "retryable": false},
        {"type": "timeline", "timeline": timeline()},
    ]));
    let frames = AgUiEncoder::new("t", "r").encode_all(&failed);
    match &frames.last().unwrap().event.kind {
        AgUiKind::RunError { message, code, .. } => {
            assert_eq!(message, "bad key");
            assert_eq!(code.as_deref(), Some("failed"));
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn an_unanswered_question_ends_the_run_as_an_interrupt() {
    let run = events(json!([
        {"type": "turn_started", "turn": 1},
        {"type": "tool_call_started", "call_id": "c1", "name": "ask_user"},
        {"type": "input_requested", "request": {"id": "c1", "kind": "form", "prompt": "Name?",
         "schema": {"type": "string"}}},
        {"type": "turn_finished", "turn": 1, "stop": {"type": "interrupted"}},
    ]));
    let frames = AgUiEncoder::new("t", "r").encode_all(&run);
    // The cut-off call is closed before the step ends.
    let kinds: Vec<_> = frames.iter().map(|f| f.event.type_name()).collect();
    let end = kinds.iter().position(|k| k == "TOOL_CALL_END").unwrap();
    let step_end = kinds.iter().position(|k| k == "STEP_FINISHED").unwrap();
    assert!(end < step_end, "{kinds:?}");
    match &frames.last().unwrap().event.kind {
        AgUiKind::RunFinished {
            outcome: Some(RunOutcome::Interrupt { interrupts }),
            ..
        } => {
            assert_eq!(interrupts.len(), 1);
            assert_eq!(interrupts[0].id, "c1");
            assert_eq!(interrupts[0].reason, "input_required");
            assert_eq!(
                interrupts[0].response_schema,
                Some(json!({"type": "string"}))
            );
        }
        other => panic!("{other:?}"),
    }

    let cancelled = events(json!([
        {"type": "turn_started", "turn": 1},
        {"type": "turn_finished", "turn": 1, "stop": {"type": "interrupted"}},
    ]));
    let frames = AgUiEncoder::new("t", "r").encode_all(&cancelled);
    assert!(matches!(
        frames.last().unwrap().event.kind,
        AgUiKind::RunFinished {
            outcome: Some(RunOutcome::Cancelled),
            ..
        }
    ));
}

#[test]
fn a_redactor_runs_before_encoding() {
    let run = events(json!([
        {"type": "text_delta", "text": "key sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789ABCD"},
        {"type": "tool_call_ready", "call_id": "c1", "name": "mcp__crm__lookup",
         "input": {"email": "bob@example.com"}},
    ]));
    let mut enc = AgUiEncoder::new("t", "r").with_redactor(EventRedactor::new(
        Redactor::builtin(),
        PayloadPolicy::builtin(),
    ));
    let frames = enc.encode_all(&run);
    let wire = serde_json::to_string(&frames).unwrap();
    assert!(!wire.contains("sk-ant-api03"), "{wire}");
    assert!(!wire.contains("bob@example.com"), "{wire}");
    assert!(wire.contains("[REDACTED:tool_input:mcp]"), "{wire}");
    assert!(enc.redactor().is_some());
}
