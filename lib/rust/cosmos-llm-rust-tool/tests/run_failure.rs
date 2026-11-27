//! Run failure classification over event streams.

#![cfg(feature = "agent")]

use std::time::Duration;

use cosmos_llm::failure::FailureCategory;
use cosmos_llm::CosmosError;
use cosmos_llm_tool::failure::{
    classify_run, EvidenceLevel, FailureMechanism, FailureStage, RepairOwner, TextSource,
    UserAction,
};
use cosmos_llm_tool::{AgentEvent, ToolOrigin, ToolOutcome, TurnStop};
use serde_json::json;

fn turn(n: u32) -> AgentEvent {
    AgentEvent::TurnStarted { turn: n }
}

fn text(t: &str) -> AgentEvent {
    AgentEvent::TextDelta { text: t.into() }
}

fn error_event(message: &str, retryable: bool) -> AgentEvent {
    AgentEvent::Error {
        message: message.into(),
        retryable,
    }
}

/// Turn 1 calls a tool and gets its result; turn 2 is about to start.
fn tool_turn(result: ToolOutcome) -> Vec<AgentEvent> {
    vec![
        turn(1),
        text("Reading it."),
        AgentEvent::ToolCallStarted {
            call_id: "call_1".into(),
            name: "read".into(),
            origin: ToolOrigin::Native,
        },
        AgentEvent::ToolCallReady {
            call_id: "call_1".into(),
            name: "read".into(),
            input: json!({"path": "src/lib.rs"}),
            origin: ToolOrigin::Native,
        },
        AgentEvent::ToolStarted {
            call_id: "call_1".into(),
        },
        AgentEvent::ToolFinished {
            call_id: "call_1".into(),
            result,
        },
        AgentEvent::TurnFinished {
            turn: 1,
            stop: TurnStop::ToolUse,
        },
    ]
}

fn timeout() -> CosmosError {
    CosmosError::Timeout {
        provider: "openai".into(),
        elapsed: Duration::from_secs(60),
    }
}

#[test]
fn structured_code_wins() {
    let err = CosmosError::Server {
        provider: "anthropic".into(),
        status: 529,
        message: "Overloaded".into(),
    };
    let v = classify_run(&[turn(1)], Some(&err));
    assert_eq!(v.category, FailureCategory::Server);
    assert_eq!(v.code, "cosmos.server.529");
    assert_eq!(v.evidence_level, EvidenceLevel::StructuredCode);
    assert_eq!(v.evidence.error_variant.as_deref(), Some("server"));
    assert_eq!(v.evidence.http_status, Some(529));
    assert_eq!(v.evidence.pattern_rule, None);
    assert!(v.retryable);
    assert_eq!(v.mechanism, FailureMechanism::ProviderUnavailable);
}

#[test]
fn text_refines_a_generic_error_and_says_so() {
    let err = CosmosError::InvalidRequest {
        provider: "openai".into(),
        message: "n_keep >= n_ctx".into(),
        param: None,
    };
    let v = classify_run(&[turn(1)], Some(&err));
    assert_eq!(v.category, FailureCategory::ContextLength);
    assert_eq!(v.code, "pattern.context_length");
    assert_eq!(v.evidence_level, EvidenceLevel::TextPattern);
    assert_eq!(v.evidence.text_source, Some(TextSource::Error));
    assert_eq!(v.evidence.error_variant.as_deref(), Some("invalid_request"));
    assert_eq!(v.user_action, UserAction::ReduceContext);
    assert!(!v.retryable);
}

#[test]
fn error_event_text_is_used_without_an_error_value() {
    let events = [
        turn(1),
        error_event("Insufficient credits. Add more", false),
    ];
    let v = classify_run(&events, None);
    assert_eq!(v.category, FailureCategory::InsufficientQuota);
    assert_eq!(v.evidence.text_source, Some(TextSource::ErrorEvent));
    assert_eq!(v.repair_owner, RepairOwner::User);
}

#[test]
fn checking_quota_is_not_hard_quota() {
    let events = [turn(1), error_event("checking quota", true)];
    let v = classify_run(&events, None);
    assert_ne!(v.category, FailureCategory::InsufficientQuota);
    assert_eq!(v.code, "agent.error");
    // Unmatched: the event's own retryable flag stands.
    assert!(v.retryable);
}

#[test]
fn only_the_last_attempt_counts() {
    let auth = CosmosError::Authentication {
        provider: "openai".into(),
        message: "invalid api key".into(),
    };
    let events = [
        turn(1),
        error_event(&timeout().to_string(), true),
        turn(1),
        error_event(&auth.to_string(), false),
    ];
    let v = classify_run(&events, Some(&auth));
    assert_eq!(v.category, FailureCategory::Authentication);
    assert_eq!(v.evidence.attempt, 2);
    assert_eq!(v.evidence.attempt_start, 2);

    // Same, with only the events to go on.
    let v = classify_run(&events, None);
    assert_eq!(v.category, FailureCategory::Authentication);

    // And attempt 1's timeout does not leak into an attempt with no error.
    let events = [turn(1), error_event("Request timed out.", true), turn(1)];
    let v = classify_run(&events, None);
    assert_ne!(v.category, FailureCategory::Timeout);
    assert_eq!(v.code, "agent.terminated_unknown");
}

#[test]
fn a_turn_counter_reset_starts_an_attempt() {
    // A log that starts mid-run: turn 3 then a fresh run.
    let events = [turn(3), error_event("Overloaded", true), turn(1), turn(2)];
    let v = classify_run(&events, Some(&timeout()));
    assert_eq!(v.evidence.attempt, 2);
    assert_eq!(v.evidence.attempt_start, 2);
    assert_eq!(v.evidence.turn, Some(2));
}

#[test]
fn failure_after_a_tool_result_is_post_tool_resume() {
    let mut events = tool_turn(ToolOutcome::text("fn main() {}"));
    events.push(turn(2));
    let v = classify_run(&events, Some(&timeout()));
    assert_eq!(v.stage, FailureStage::PostToolResume);
    assert_eq!(v.mechanism, FailureMechanism::PostToolResumeTimeout);
    assert_eq!(v.evidence.turn, Some(2));

    // Also when the error lands before the next turn starts.
    let events = tool_turn(ToolOutcome::text("ok"));
    let v = classify_run(&events, Some(&timeout()));
    assert_eq!(v.stage, FailureStage::PostToolResume);
}

#[test]
fn stages_follow_the_event_shape() {
    let v = classify_run(&[turn(1)], Some(&timeout()));
    assert_eq!(v.stage, FailureStage::FirstTokenWait);
    assert_eq!(v.mechanism, FailureMechanism::FirstTokenTimeout);

    let v = classify_run(&[turn(1), text("Hel")], Some(&timeout()));
    assert_eq!(v.stage, FailureStage::MidStream);
    assert_eq!(v.mechanism, FailureMechanism::StreamIdleTimeout);

    let mut events = tool_turn(ToolOutcome::text("ok"));
    events.truncate(5); // through ToolStarted
    let v = classify_run(&events, Some(&timeout()));
    assert_eq!(v.stage, FailureStage::ToolOutstanding);
    assert_eq!(v.mechanism, FailureMechanism::ToolTimeout);

    // Output after the tool result moves the stage back to mid-stream.
    let mut events = tool_turn(ToolOutcome::text("ok"));
    events.extend([turn(2), text("Done")]);
    let v = classify_run(&events, Some(&timeout()));
    assert_eq!(v.stage, FailureStage::MidStream);
}

#[test]
fn lifecycle_fallbacks_always_give_a_code() {
    let v = classify_run(&[], None);
    assert_eq!(v.category, FailureCategory::Unknown);
    assert_eq!(v.code, "agent.terminated_unknown");
    assert_eq!(v.evidence_level, EvidenceLevel::None);
    assert_eq!(v.stage, FailureStage::FirstTokenWait);

    let stopped = |stop| {
        classify_run(
            &[
                turn(1),
                text("hi"),
                AgentEvent::TurnFinished { turn: 1, stop },
            ],
            None,
        )
    };
    assert_eq!(
        stopped(TurnStop::Interrupted).category,
        FailureCategory::Cancelled
    );
    assert_eq!(
        stopped(TurnStop::Aborted).category,
        FailureCategory::Aborted
    );
    let steps = stopped(TurnStop::Steps);
    assert_eq!(steps.category, FailureCategory::LimitReached);
    assert_eq!(steps.code, "stop.steps");
    assert_eq!(steps.evidence.turn_stop, Some(TurnStop::Steps));
    let looped = stopped(TurnStop::LoopDetected);
    assert_eq!(looped.category, FailureCategory::LimitReached);
    assert_eq!(looped.code, "stop.loop_detected");

    let empty = classify_run(
        &[
            turn(1),
            AgentEvent::TurnFinished {
                turn: 1,
                stop: TurnStop::EndTurn,
            },
        ],
        None,
    );
    assert_eq!(empty.category, FailureCategory::EmptyOutput);
    assert_eq!(empty.evidence_level, EvidenceLevel::LifecycleSignal);

    let tool_failed = classify_run(&tool_turn(ToolOutcome::error("no such file")), None);
    assert_eq!(tool_failed.category, FailureCategory::ToolError);
    assert_eq!(tool_failed.code, "lifecycle.tool_error");
    assert_eq!(tool_failed.stage, FailureStage::PostToolResume);

    let mut outstanding = tool_turn(ToolOutcome::text("ok"));
    outstanding.truncate(5);
    let v = classify_run(&outstanding, None);
    assert_eq!(v.code, "lifecycle.tool_outstanding");
}

#[test]
fn every_category_from_an_error_value_has_a_code() {
    let errors = [
        CosmosError::Cancelled,
        CosmosError::config("no key"),
        CosmosError::streaming("openai", "malformed chunk"),
        CosmosError::Api {
            provider: "openai".into(),
            message: "something odd".into(),
        },
    ];
    for err in &errors {
        let v = classify_run(&[turn(1)], Some(err));
        assert!(v.code.starts_with("cosmos."), "{err}: {}", v.code);
        assert!(!v.classifier_version.is_empty());
    }
    let v = classify_run(&[turn(1)], Some(&errors[2]));
    assert_eq!(v.evidence_level, EvidenceLevel::ProtocolError);
}
