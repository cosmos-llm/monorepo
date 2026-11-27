//! Golden-file round trips for the IRs, through JSON and TrongoScript.

use cosmos_llm_tool::{OutputLimit, Truncate};

fn expected() -> OutputLimit {
    OutputLimit::new()
        .max_bytes(12_000)
        .max_lines(500)
        .strategy(Truncate::HeadTail { head_ratio: 0.25 })
}

#[test]
fn output_limit_json_golden() {
    let src = include_str!("golden/output_limit.json");
    let ir: OutputLimit = serde_json::from_str(src).unwrap();
    assert_eq!(ir, expected());
    let back: OutputLimit = serde_json::from_str(&serde_json::to_string(&ir).unwrap()).unwrap();
    assert_eq!(back, ir);
}

#[cfg(feature = "trongo")]
#[test]
fn output_limit_trongo_golden() {
    use cosmos_llm_tool::trongo::{from_trongo, to_trongo};

    let src = include_str!("golden/output_limit.trongo");
    let ir: OutputLimit = from_trongo(src).unwrap();
    assert_eq!(ir, expected());
    // Dump is stable and re-evaluates to the same value.
    let dumped = to_trongo(&ir).unwrap();
    assert_eq!(from_trongo::<OutputLimit>(&dumped).unwrap(), ir);
    // And JSON and trongo goldens agree.
    let j: OutputLimit = serde_json::from_str(include_str!("golden/output_limit.json")).unwrap();
    assert_eq!(j, ir);
}

#[cfg(feature = "agent")]
mod loop_irs {
    use cosmos_llm::ContentBlock;
    use cosmos_llm_tool::fs::{ToolFs, VfsFs};
    use cosmos_llm_tool::loop_guard::{LoopAction, LoopDetection, LoopTrigger};
    use cosmos_llm_tool::parameter::ParameterDef;
    use cosmos_llm_tool::run_retry::CONTINUATION_MESSAGE;
    use cosmos_llm_tool::{
        run_rounds, Completion, CompletionEvidence, DeadlineHit, DeadlineKind, Deadlines,
        OutputContract, RoundResult, RoundsOutcome, RunVerdict, RunWrites, StopReason,
    };
    use cosmos_llm_tool::{
        AgentEvent, ApprovalRequest, ApprovalScope, Decision, LoopGuardMode, LoopPolicy,
        OutputLimit, ParameterType, RetryDecision, RetrySuppression, RunRetryPolicy, SideEffects,
        ThreadStatus, TokenUsage, ToolDefinition, ToolEffect, ToolHints, ToolOrigin, ToolOutcome,
        ToolSpec, TurnStop, UsageLedger, UserInput,
    };
    use serde::{de::DeserializeOwned, Serialize};
    use serde_json::json;
    use std::path::Path;
    use std::time::Duration;

    pub fn tool_spec() -> ToolSpec {
        ToolDefinition::new("read")
            .description("Read a file")
            .param("path", ParameterType::String, true, "File path")
            .push_param(
                ParameterDef::new("limit", ParameterType::Integer, false, "Max lines")
                    .with_default(json!(200)),
            )
            .read_only(true)
            .effect(ToolEffect::ReadOnly)
            .idempotent(true)
            .timeout(Duration::from_secs(5))
            .output_limit(OutputLimit::new().max_lines(500))
            .spec()
    }

    pub fn tool_outcome() -> ToolOutcome {
        ToolOutcome::text("edited src/lib.rs (+2 -1)")
            .with_display(json!({"path": "src/lib.rs", "added": 2, "removed": 1}))
    }

    pub fn loop_policy() -> LoopPolicy {
        let mut p = LoopPolicy::with_mode(LoopGuardMode::Halt);
        p.repeat_warn = 3;
        p
    }

    pub fn loop_detections() -> Vec<LoopDetection> {
        vec![
            LoopDetection::new(
                LoopTrigger::RepeatedFailure,
                LoopAction::Warn,
                4,
                "bash",
                "bash: cargo test",
            ),
            LoopDetection::new(
                LoopTrigger::ConsecutiveFailures,
                LoopAction::Halt,
                10,
                "edit",
                "edit: src/lib.rs: fn old()",
            ),
        ]
    }

    pub fn approval_request() -> ApprovalRequest {
        let mut req = ApprovalRequest::new("call_1", "edit", json!({"file_path": "src/lib.rs"}));
        req.preview = Some(json!({"diff": "-old\n+new\n"}));
        req.hints = ToolHints::new().destructive(true).paths(["src/lib.rs"]);
        req
    }

    pub fn decisions() -> Vec<Decision> {
        vec![
            Decision::Allow,
            Decision::AllowAlways {
                scope: ApprovalScope::Tool {
                    name: "shell".into(),
                },
            },
            Decision::AllowAlways {
                scope: ApprovalScope::Path {
                    name: "edit".into(),
                    prefix: "src".into(),
                },
            },
            Decision::deny("not now"),
            Decision::Deny { reason: None },
            Decision::Abort,
        ]
    }

    pub fn events() -> Vec<AgentEvent> {
        let usage = TokenUsage {
            prompt_tokens: 10,
            completion_tokens: 5,
            total_tokens: 15,
            steps: 1,
            ..TokenUsage::default()
        };
        vec![
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::ThinkingDelta { text: "hmm".into() },
            AgentEvent::TextDelta {
                text: "Let me look.".into(),
            },
            AgentEvent::ToolCallStarted {
                call_id: "call_1".into(),
                name: "edit".into(),
                origin: ToolOrigin::Native,
            },
            AgentEvent::ToolCallArgsDelta {
                call_id: "call_1".into(),
                delta: "{\"file_path\":".into(),
            },
            AgentEvent::ToolCallReady {
                call_id: "call_1".into(),
                name: "edit".into(),
                input: json!({"file_path": "src/lib.rs"}),
                origin: ToolOrigin::Native,
            },
            AgentEvent::ApprovalRequested {
                request: approval_request(),
            },
            AgentEvent::ApprovalResolved {
                call_id: "call_1".into(),
                decision: Decision::Allow,
            },
            AgentEvent::ToolStarted {
                call_id: "call_1".into(),
            },
            AgentEvent::ToolOutputDelta {
                call_id: "call_1".into(),
                chunk: "compiling".into(),
            },
            AgentEvent::ToolFinished {
                call_id: "call_1".into(),
                result: tool_outcome(),
            },
            AgentEvent::InputDelivered {
                text: "also the docs".into(),
            },
            AgentEvent::Usage {
                turn: usage,
                total: usage,
            },
            AgentEvent::TurnFinished {
                turn: 1,
                stop: TurnStop::ToolUse,
            },
            AgentEvent::LoopWarned {
                detection: loop_detections()[0].clone(),
            },
            AgentEvent::LoopHalted {
                detection: loop_detections()[1].clone(),
            },
            AgentEvent::TurnFinished {
                turn: 2,
                stop: TurnStop::LoopDetected,
            },
            AgentEvent::Error {
                message: "rate limited".into(),
                retryable: true,
            },
            AgentEvent::RetryDecided {
                attempt: 1,
                decision: RetryDecision::Stop {
                    reason: RetrySuppression::UserVisibleOutputSeen,
                },
            },
        ]
    }

    /// What the run-integrity layer adds: a stream warning and the stop it
    /// causes.
    pub fn integrity_events() -> Vec<AgentEvent> {
        vec![
            AgentEvent::StreamWarning {
                warning: cosmos_llm::StreamWarning::new(
                    cosmos_llm::StreamWarningKind::FabricatedRoleMarker,
                    "the model wrote a '## user' line; the text from it on was dropped",
                ),
            },
            AgentEvent::TurnFinished {
                turn: 1,
                stop: TurnStop::OutputRejected,
            },
            AgentEvent::Marker {
                marker: done_marker(),
            },
            AgentEvent::RunVerdict {
                verdict: run_verdicts()[0].clone(),
            },
            AgentEvent::DeadlineReached {
                hit: DeadlineHit::new(DeadlineKind::Idle, 60_000),
            },
            AgentEvent::TurnFinished {
                turn: 3,
                stop: TurnStop::TimedOut,
            },
        ]
    }

    pub fn deadlines() -> Deadlines {
        Deadlines::new()
            .total(Duration::from_secs(600))
            .per_step(Duration::from_secs(120))
            .idle(Duration::from_secs(60))
    }

    /// A critique that hit its total deadline after round 2.
    pub fn rounds_outcome() -> RoundsOutcome<String> {
        let d = Deadlines::new().total(Duration::from_millis(2_500));
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .build()
            .unwrap();
        rt.block_on(run_rounds(
            &d,
            &cosmos_llm::CancellationToken::new(),
            3,
            |n, _| async move {
                let wait = if n == 3 { 10_000 } else { 1_000 };
                tokio::time::sleep(Duration::from_millis(wait)).await;
                RoundResult::scored(f64::from(n) / 4.0, format!("draft {n}"))
            },
        ))
    }

    /// An authenticated done marker, as the extractor reports it.
    pub fn done_marker() -> cosmos_llm::Marker {
        let protocol = cosmos_llm::MarkerProtocol::done()
            .with_nonce("3f9c2a7d10b84e56")
            .with_attr("status");
        let mut x = protocol.extractor();
        x.feed(r#"Fixed it.<cosmos-done key="3f9c2a7d10b84e56" status="ok"/>"#)
            .markers
            .remove(0)
    }

    pub fn output_contract() -> OutputContract {
        OutputContract::new("out/report.md")
            .media_type("text/markdown")
            .written_this_run()
    }

    pub fn completion_evidence() -> CompletionEvidence {
        let events = [
            AgentEvent::TurnStarted { turn: 2 },
            AgentEvent::TextDelta {
                text: "Fixed it.".into(),
            },
            AgentEvent::Marker {
                marker: done_marker(),
            },
            AgentEvent::TextDelta {
                text: " One file changed.".into(),
            },
        ];
        let mut e =
            CompletionEvidence::from_events(&events, StopReason::Finished, Some("stop".into()));
        e.done_marker = Some("cosmos-done".into());
        e
    }

    /// One verdict per completion kind, and each deliverable status.
    pub fn run_verdicts() -> Vec<RunVerdict> {
        let fs = VfsFs::empty();
        fs.write(Path::new("out/report.md"), b"# Q3").unwrap();
        fs.write(Path::new("out/data.json"), b"{oops").unwrap();
        let contract = output_contract();
        let check = |c: &OutputContract, ok: bool, w: &RunWrites| c.check(ok, &fs, w);
        let written = RunWrites::new(["out/report.md"]);
        let none = RunWrites::default();
        let elsewhere = RunWrites::new(["notes.md"]);
        let missing = OutputContract::new("out/missing.md");
        let json = OutputContract::new("out/data.json").media_type("application/json");
        vec![
            RunVerdict::new(
                Completion::assess(&completion_evidence()),
                Some(check(&contract, true, &written)),
            ),
            RunVerdict::new(Completion::Done, Some(check(&contract, false, &none))),
            RunVerdict::new(
                Completion::Truncated {
                    finish_reason: "max_tokens".into(),
                },
                Some(check(&missing, true, &none)),
            ),
            RunVerdict::new(
                Completion::AskedUser,
                Some(check(&missing, true, &elsewhere)),
            ),
            RunVerdict::new(
                Completion::Unfinished {
                    todos: vec!["update the changelog".into()],
                },
                Some(check(&contract, true, &none)),
            ),
            RunVerdict::new(
                Completion::NoSignal {
                    stop: StopReason::Steps,
                },
                Some(check(&OutputContract::new("out"), true, &none)),
            ),
            RunVerdict::new(Completion::Done, Some(check(&json, true, &none))),
            RunVerdict::new(
                Completion::Done,
                Some(check(&OutputContract::new("../etc/passwd"), true, &none)),
            ),
            RunVerdict::new(Completion::Done, None),
        ]
    }

    /// What a foreign agent's run adds: calls it makes itself, a target path
    /// known mid-stream, a reasoning-token count, a raw frame and a reseeded
    /// session.
    pub fn backend_events() -> Vec<AgentEvent> {
        let origin = ToolOrigin::backend("claude", "Write");
        vec![
            AgentEvent::ThinkingTokens { tokens: 150 },
            AgentEvent::ToolCallStarted {
                call_id: "toolu_1".into(),
                name: "write".into(),
                origin: origin.clone(),
            },
            AgentEvent::ToolCallTarget {
                call_id: "toolu_1".into(),
                path: "src/main.rs".into(),
            },
            AgentEvent::ToolCallReady {
                call_id: "toolu_1".into(),
                name: "write".into(),
                input: json!({"file_path": "src/main.rs", "content": "fn main() {}\n"}),
                origin,
            },
            AgentEvent::ApprovalRequested {
                request: ApprovalRequest::new("toolu_2", "bash", json!({"command": "ls"}))
                    .with_origin(ToolOrigin::backend("codex", "command_execution")),
            },
            AgentEvent::ToolInFlight {
                call_id: "ws_1".into(),
                name: "web_search".into(),
                origin: ToolOrigin::Backend {
                    id: "codex".into(),
                    tool: None,
                },
            },
            AgentEvent::Raw {
                source: "codex".into(),
                value: json!({"type": "item.completed", "item": {"type": "todo_list"}}),
            },
            AgentEvent::SessionReseeded {
                backend: "claude".into(),
                reasons: vec!["resume_rejected".into()],
            },
        ]
    }

    /// A paid-request policy allowing two recoveries, with resume off.
    pub fn run_retry_policy() -> RunRetryPolicy {
        RunRetryPolicy::default()
            .max_retries(2)
            .resume(false)
            .replay_idempotent_tools(true)
            .billable(true)
    }

    pub fn retry_decisions() -> Vec<RetryDecision> {
        vec![
            RetryDecision::Retry { delay_ms: 250 },
            RetryDecision::Resume {
                delay_ms: 20_000,
                message: CONTINUATION_MESSAGE.into(),
            },
            RetryDecision::Stop {
                reason: RetrySuppression::BillableNetworkRejection,
            },
        ]
    }

    /// What the `events()` fixture did: two visible deltas and one
    /// successful, non-idempotent `edit` that writes.
    pub fn side_effects() -> SideEffects {
        let edit = ToolDefinition::new("edit")
            .effect(ToolEffect::Mutating)
            .spec();
        SideEffects::from_events(&events(), &[tool_spec(), edit])
    }

    /// A timeout waiting for the model after a tool result, on a retry.
    pub fn run_failure() -> cosmos_llm_tool::RunFailure {
        let mut events = vec![
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::Error {
                message: "rate limited".into(),
                retryable: true,
            },
        ];
        events.extend(self::events().into_iter().take(14));
        events.push(AgentEvent::TurnStarted { turn: 2 });
        let err = cosmos_llm::CosmosError::Timeout {
            provider: "anthropic".into(),
            elapsed: Duration::from_secs(120),
        };
        cosmos_llm_tool::classify_run(&events, Some(&err))
    }

    /// Two own requests (Anthropic-shaped, then OpenAI-shaped) and one
    /// inherited from a subagent, with an aggregate that does not match.
    pub fn usage_ledger() -> UsageLedger {
        use cosmos_llm::{CostStatus, InputAccounting, UnpricedReason, Usage, UsageSource};

        let unreported = CostStatus::Unpriced {
            reason: UnpricedReason::NotReported,
        };
        let mut ledger = UsageLedger::new();
        ledger.record(
            Some("msg_01".into()),
            1,
            Some(
                Usage::from_tokens(1000, 20)
                    .with_cache(0, 800)
                    .with_provenance(InputAccounting::Additive, UsageSource::Provider)
                    .with_cost_status(unreported),
            ),
        );
        ledger.record(
            None,
            2,
            Some(
                Usage::from_tokens(1030, 10)
                    .with_cache(1000, 0)
                    .with_provenance(InputAccounting::Inclusive, UsageSource::Provider)
                    .with_cost(0.0012),
            ),
        );
        let mut child = UsageLedger::new();
        child.record(
            None,
            1,
            Some(
                Usage::from_tokens(0, 4)
                    .with_provenance(InputAccounting::Inclusive, UsageSource::Estimated)
                    .with_cost_status(CostStatus::NotMetered),
            ),
        );
        ledger.inherit("call_7/", &child);
        let mut aggregate = ledger.total();
        aggregate.steps = 2;
        aggregate.prompt_tokens += 1;
        ledger.close(aggregate);
        ledger
    }

    /// Startup, a two-second approval wait, a tool, then a finished turn.
    pub fn run_timeline() -> cosmos_llm_tool::RunTimeline {
        let ms = Duration::from_millis;
        let mut t = cosmos_llm_tool::RunTimeline::new();
        t.observe_at(&AgentEvent::TurnStarted { turn: 1 }, ms(12));
        t.observe_at(
            &AgentEvent::ThinkingDelta {
                text: String::new(),
            },
            ms(240),
        );
        t.observe_at(
            &AgentEvent::TextDelta {
                text: "On it.".into(),
            },
            ms(410),
        );
        t.observe_at(
            &AgentEvent::ApprovalRequested {
                request: approval_request(),
            },
            ms(500),
        );
        t.observe_at(
            &AgentEvent::ApprovalResolved {
                call_id: "call_1".into(),
                decision: Decision::Allow,
            },
            ms(2500),
        );
        t.observe_at(
            &AgentEvent::ToolStarted {
                call_id: "call_1".into(),
            },
            ms(2510),
        );
        t.observe_at(
            &AgentEvent::ToolFinished {
                call_id: "call_1".into(),
                result: tool_outcome(),
            },
            ms(3010),
        );
        t.observe_at(
            &AgentEvent::TurnFinished {
                turn: 1,
                stop: TurnStop::EndTurn,
            },
            ms(3200),
        );
        t.seal(ms(3205));
        t
    }

    pub fn user_input() -> UserInput {
        UserInput::from_blocks(vec![
            ContentBlock::text("fix the build"),
            ContentBlock::text("it fails on CI"),
        ])
    }

    pub fn statuses() -> Vec<ThreadStatus> {
        vec![
            ThreadStatus::Idle,
            ThreadStatus::Running,
            ThreadStatus::AwaitingApproval,
        ]
    }

    #[cfg(feature = "trongo")]
    pub fn json_dump<T: Serialize>(v: &T) -> String {
        serde_json::to_string_pretty(v).unwrap() + "\n"
    }

    pub fn check<T>(name: &str, json_src: &str, trongo_src: &str, expected: &T)
    where
        T: Serialize + DeserializeOwned + PartialEq + std::fmt::Debug,
    {
        let from_json: T = serde_json::from_str(json_src).unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!(&from_json, expected, "{name}.json");
        let back: T = serde_json::from_str(&serde_json::to_string(&from_json).unwrap()).unwrap();
        assert_eq!(&back, expected, "{name} json round trip");

        #[cfg(feature = "trongo")]
        {
            use cosmos_llm_tool::trongo::{from_trongo, to_trongo};
            let from_t: T = from_trongo(trongo_src).unwrap_or_else(|e| panic!("{name}: {e}"));
            assert_eq!(&from_t, expected, "{name}.trongo");
            let dumped = to_trongo(&from_t).unwrap();
            assert_eq!(&from_trongo::<T>(&dumped).unwrap(), expected, "{name} dump");
        }
        let _ = trongo_src;
    }
}

#[cfg(feature = "agent")]
mod loop_golden {
    use super::loop_irs::*;

    macro_rules! golden {
        ($test:ident, $file:literal, $expected:expr) => {
            #[test]
            fn $test() {
                check(
                    $file,
                    include_str!(concat!("golden/", $file, ".json")),
                    include_str!(concat!("golden/", $file, ".trongo")),
                    &$expected,
                );
            }
        };
    }

    golden!(tool_spec_golden, "tool_spec", tool_spec());
    golden!(tool_outcome_golden, "tool_outcome", tool_outcome());
    golden!(
        approval_request_golden,
        "approval_request",
        approval_request()
    );
    golden!(decision_golden, "decision", decisions());
    golden!(agent_event_golden, "agent_event", events());
    golden!(backend_event_golden, "backend_event", backend_events());
    golden!(output_contract_golden, "output_contract", output_contract());
    golden!(
        completion_evidence_golden,
        "completion_evidence",
        completion_evidence()
    );
    golden!(run_verdict_golden, "run_verdict", run_verdicts());
    golden!(deadlines_golden, "deadlines", deadlines());
    golden!(rounds_outcome_golden, "rounds_outcome", rounds_outcome());
    golden!(
        integrity_event_golden,
        "integrity_event",
        integrity_events()
    );
    golden!(user_input_golden, "user_input", user_input());
    golden!(thread_status_golden, "thread_status", statuses());
    golden!(loop_policy_golden, "loop_policy", loop_policy());
    golden!(loop_detection_golden, "loop_detection", loop_detections());
    golden!(run_failure_golden, "run_failure", run_failure());

    golden!(usage_ledger_golden, "usage_ledger", usage_ledger());
    golden!(
        run_retry_policy_golden,
        "run_retry_policy",
        run_retry_policy()
    );
    golden!(retry_decision_golden, "retry_decision", retry_decisions());
    golden!(side_effects_golden, "side_effects", side_effects());
    golden!(run_timeline_golden, "run_timeline", run_timeline());

    #[test]
    fn the_timeline_fixture_blames_the_approval() {
        use cosmos_llm_tool::PhaseName;
        let t = run_timeline();
        assert_eq!(t.bottleneck().unwrap().name, PhaseName::ApprovalWait);
        assert_eq!(t.tool_occupancy().duration_us, 500_000);
        assert_eq!(
            t.time_to_first_token(),
            Some(std::time::Duration::from_millis(398))
        );
    }

    #[test]
    fn the_ledger_fixture_is_a_mismatch() {
        let ledger = usage_ledger();
        assert_eq!(ledger.reconciles, Some(false));
        assert_eq!(ledger.total().prompt_tokens, 2030);
        assert_eq!(ledger.total_with_inherited().completion_tokens, 34);
        // Same uncached input whichever way the provider counted.
        let first = ledger.requests[0].usage.as_ref().unwrap();
        assert_eq!(first.uncached_input(), 200);
    }

    /// Regenerates the golden files: `UPDATE_GOLDEN=1 cargo test --all-features
    /// --test golden_ir regenerate`. Review the diff before committing.
    #[cfg(feature = "trongo")]
    #[test]
    fn regenerate() {
        if std::env::var_os("UPDATE_GOLDEN").is_none() {
            return;
        }
        let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/golden");
        fn write<T: serde::Serialize>(dir: &str, name: &str, v: &T) {
            std::fs::write(format!("{dir}/{name}.json"), json_dump(v)).unwrap();
            std::fs::write(
                format!("{dir}/{name}.trongo"),
                cosmos_llm_tool::trongo::to_trongo(v).unwrap() + "\n",
            )
            .unwrap();
        }
        write(dir, "tool_spec", &tool_spec());
        write(dir, "tool_outcome", &tool_outcome());
        write(dir, "approval_request", &approval_request());
        write(dir, "decision", &decisions());
        write(dir, "agent_event", &events());
        write(dir, "backend_event", &backend_events());
        write(dir, "integrity_event", &integrity_events());
        write(dir, "output_contract", &output_contract());
        write(dir, "completion_evidence", &completion_evidence());
        write(dir, "run_verdict", &run_verdicts());
        write(dir, "deadlines", &deadlines());
        write(dir, "rounds_outcome", &rounds_outcome());
        write(dir, "user_input", &user_input());
        write(dir, "thread_status", &statuses());
        write(dir, "loop_policy", &loop_policy());
        write(dir, "loop_detection", &loop_detections());
        write(dir, "run_failure", &run_failure());
        write(dir, "usage_ledger", &usage_ledger());
        write(dir, "run_retry_policy", &run_retry_policy());
        write(dir, "retry_decision", &retry_decisions());
        write(dir, "side_effects", &side_effects());
        write(dir, "run_timeline", &run_timeline());
    }
}
