//! The ACP client end to end against a scripted fake agent.
//!
//! This test binary is its own agent: run with `FAKE_ACP_SCENARIO` set, it
//! speaks ACP on stdin/stdout following that scenario instead of running
//! tests. It has no harness (`harness = false`), so nothing else is printed
//! on stdout. Pass a substring to run only the tests whose names match.

use std::io::{BufRead, Write};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use cosmos_llm::CancellationToken;
use cosmos_llm::Message;
use cosmos_llm_backend::acp::{AcpSettings, PermissionOutcome};
use cosmos_llm_backend::resume::RejectionSignal;
use cosmos_llm_backend::{
    run, run_resumable, BackendSpec, Conversation, Detected, Posture, ResumeRecord, ResumeRun,
    ResumeVerdict, RunOptions, RunOutcome, SteerHandle, SteerRefused, Steering, Turn,
};
use cosmos_llm_tool::{
    AgentEvent, ApprovalScope, Decision, FnApprover, ToolOrigin, ToolOutcome, TurnStop,
};
use serde_json::{json, Value};
use tokio::sync::mpsc;

// ---------------------------------------------------------------- the agent

struct Agent {
    lines: std::io::Lines<std::io::StdinLock<'static>>,
    model: Option<String>,
}

fn send(v: &Value) {
    let mut out = std::io::stdout().lock();
    writeln!(out, "{v}").unwrap();
    out.flush().unwrap();
}

fn respond(id: &Value, result: Value) {
    send(&json!({"jsonrpc": "2.0", "id": id, "result": result}));
}

fn update(update: Value) {
    send(&json!({
        "jsonrpc": "2.0", "method": "session/update",
        "params": {"sessionId": "s", "update": update}
    }));
}

fn say(text: &str) {
    update(
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}),
    );
}

impl Agent {
    fn next(&mut self) -> Option<Value> {
        let line = self.lines.next()?.ok()?;
        Some(serde_json::from_str(&line).expect("client sent bad JSON"))
    }

    /// Reads until the response to our request `id`.
    fn answer(&mut self, id: u64) -> Value {
        loop {
            let m = self.next().expect("client went away");
            if m["id"] == json!(id) && m.get("method").is_none() {
                return m;
            }
        }
    }

    /// Reads until `session/cancel`.
    fn await_cancel(&mut self) {
        while let Some(m) = self.next() {
            if m["method"] == "session/cancel" {
                return;
            }
        }
    }

    fn ask(&mut self, id: u64, call: &str, options: Value) -> Value {
        send(&json!({
            "jsonrpc": "2.0", "id": id, "method": "session/request_permission",
            "params": {"sessionId": "s", "toolCall": {"toolCallId": call}, "options": options}
        }));
        self.answer(id)["result"]["outcome"].clone()
    }

    fn run(mut self, scenario: &str) {
        while let Some(msg) = self.next() {
            let id = msg["id"].clone();
            match msg["method"].as_str().unwrap_or("") {
                "initialize" => respond(
                    &id,
                    json!({
                        "protocolVersion": 1,
                        "agentCapabilities": {"loadSession": scenario != "noload"},
                        "authMethods": []
                    }),
                ),
                "session/new" => respond(&id, json!({"sessionId": "new-1"})),
                "session/load" if scenario == "loadfail" => send(&json!({
                    "jsonrpc": "2.0", "id": id,
                    "error": {"code": -32002, "message": "Resource not found: session old-9"}
                })),
                "session/load" => {
                    say("OLD HISTORY");
                    respond(&id, Value::Null);
                }
                "session/set_config_option" if scenario == "set_model" => send(&json!({
                    "jsonrpc": "2.0", "id": id,
                    "error": {"code": -32601, "message": "Method not found"}
                })),
                "session/set_config_option" => {
                    self.model = msg["params"]["value"].as_str().map(str::to_owned);
                    respond(&id, json!({}));
                }
                "session/set_model" => {
                    self.model = msg["params"]["modelId"].as_str().map(str::to_owned);
                    respond(&id, json!({}));
                }
                "session/prompt" => self.prompt(scenario, &id, &msg["params"]),
                _ => {}
            }
        }
    }

    fn prompt(&mut self, scenario: &str, id: &Value, params: &Value) {
        let options = json!([
            {"optionId": "once", "name": "Allow", "kind": "allow_once"},
            {"optionId": "always", "name": "Always", "kind": "allow_always"},
            {"optionId": "reject", "name": "Reject", "kind": "reject_once"}
        ]);
        let end = json!({"stopReason": "end_turn"});
        match scenario {
            "permission" | "permission_twice" => {
                let calls: &[&str] = if scenario == "permission" {
                    &["t1"]
                } else {
                    &["t1", "t2"]
                };
                let mut chosen = Vec::new();
                for (n, call) in calls.iter().enumerate() {
                    update(json!({
                        "sessionUpdate": "tool_call", "toolCallId": call, "title": "List files",
                        "kind": "execute", "status": "pending", "rawInput": {"command": "ls"}
                    }));
                    let outcome = self.ask(900 + n as u64, call, options.clone());
                    if outcome["outcome"] == "cancelled" {
                        self.await_cancel();
                        respond(id, json!({"stopReason": "cancelled"}));
                        return;
                    }
                    let picked = outcome["optionId"].as_str().unwrap().to_owned();
                    if picked == "reject" {
                        update(
                            json!({"sessionUpdate": "tool_call_update", "toolCallId": call, "status": "failed"}),
                        );
                    } else {
                        update(
                            json!({"sessionUpdate": "tool_call_update", "toolCallId": call, "status": "in_progress"}),
                        );
                        update(json!({
                            "sessionUpdate": "tool_call_update", "toolCallId": call, "status": "completed",
                            "content": [{"type": "content", "content": {"type": "text", "text": "a.txt"}}]
                        }));
                    }
                    chosen.push(picked);
                }
                say(&format!("chose {}", chosen.join(",")));
                respond(id, end);
            }
            "noopt" => {
                update(
                    json!({"sessionUpdate": "tool_call", "toolCallId": "t1", "kind": "edit", "status": "pending"}),
                );
                let outcome = self.ask(
                    900,
                    "t1",
                    json!([{"optionId": "always", "name": "Always", "kind": "allow_always"}]),
                );
                assert_eq!(outcome["outcome"], "cancelled");
                self.await_cancel();
                respond(id, json!({"stopReason": "cancelled"}));
            }
            "unclosed" => {
                update(json!({
                    "sessionUpdate": "tool_call", "toolCallId": "t1", "kind": "read",
                    "status": "in_progress", "rawInput": {"path": "/etc/hosts"}
                }));
                say("read it");
                respond(id, end);
            }
            "silent" => {
                std::thread::sleep(Duration::from_secs(3));
                respond(id, end);
            }
            "slow" => {
                for _ in 0..4 {
                    std::thread::sleep(Duration::from_millis(300));
                    say(".");
                }
                respond(id, end);
            }
            "cancel" => {
                say("working");
                self.await_cancel();
                respond(id, json!({"stopReason": "cancelled"}));
            }
            "fs" => {
                send(&json!({
                    "jsonrpc": "2.0", "id": 77, "method": "fs/read_text_file",
                    "params": {"sessionId": "s", "path": "/etc/hosts"}
                }));
                let answer = self.answer(77);
                say(&format!("fs error {}", answer["error"]["code"]));
                respond(id, end);
            }
            "overloaded" => send(&json!({
                "jsonrpc": "2.0", "id": id,
                "error": {"code": -32603, "message": "Overloaded"}
            })),
            "steer" => {
                say("waiting");
                loop {
                    let m = self.next().expect("client went away");
                    if m["method"] == "session/steer" {
                        assert_eq!(m["params"]["sessionId"], "new-1");
                        let text = m["params"]["prompt"][0]["text"].as_str().unwrap();
                        say(&format!(" steered: {text}"));
                        respond(&m["id"], json!({}));
                        break;
                    }
                }
                respond(id, end);
            }
            "crash" => {
                eprintln!("boom: out of cheese");
                std::process::exit(3);
            }
            _ => {
                let blocks = params["prompt"].as_array().unwrap();
                let image = blocks
                    .iter()
                    .find(|b| b["type"] == "resource_link")
                    .map_or("none".to_owned(), |b| b["uri"].as_str().unwrap().to_owned());
                say(&format!(
                    "prompt={} model={} session={} image={image}",
                    blocks[0]["text"].as_str().unwrap(),
                    self.model.as_deref().unwrap_or("default"),
                    params["sessionId"].as_str().unwrap(),
                ));
                respond(
                    id,
                    json!({
                        "stopReason": "end_turn",
                        "usage": {"inputTokens": 5, "outputTokens": 2, "totalTokens": 7}
                    }),
                );
            }
        }
    }
}

// ---------------------------------------------------------------- helpers

fn spec(scenario: &str) -> BackendSpec {
    let s: BackendSpec = serde_json::from_value(json!({
        "id": "fake-acp",
        "bins": ["fake-acp"],
        "args": [{"args": ["--acp"]}],
        "prompt_delivery": {"methods": ["protocol"]},
        "stream_format": "acp_json_rpc",
        "approvals": "routed",
        "env": {"FAKE_ACP_SCENARIO": scenario}
    }))
    .unwrap();
    s.validate().unwrap();
    s
}

fn turn(dir: &Path) -> Turn {
    Turn::new("do it", dir)
}

struct Ran {
    outcome: RunOutcome,
    events: Vec<AgentEvent>,
}

impl Ran {
    fn text(&self) -> String {
        self.events
            .iter()
            .filter_map(|e| match e {
                AgentEvent::TextDelta { text } => Some(text.as_str()),
                _ => None,
            })
            .collect()
    }

    fn finished(&self, call: &str) -> &ToolOutcome {
        self.events
            .iter()
            .find_map(|e| match e {
                AgentEvent::ToolFinished { call_id, result } if call_id == call => Some(result),
                _ => None,
            })
            .unwrap_or_else(|| panic!("no ToolFinished for {call}: {:#?}", self.events))
    }

    fn last_stop(&self) -> Option<TurnStop> {
        self.events.iter().rev().find_map(|e| match e {
            AgentEvent::TurnFinished { stop, .. } => Some(*stop),
            _ => None,
        })
    }

    fn error(&self) -> Option<(&str, bool)> {
        self.events.iter().find_map(|e| match e {
            AgentEvent::Error { message, retryable } => Some((message.as_str(), *retryable)),
            _ => None,
        })
    }
}

async fn go(scenario: &str, turn: Turn, options: RunOptions) -> Ran {
    let exe = std::env::current_exe().unwrap();
    let (tx, mut rx) = mpsc::channel(16);
    let collector = tokio::spawn(async move {
        let mut out = Vec::new();
        while let Some(e) = rx.recv().await {
            out.push(e);
        }
        out
    });
    let outcome = run(
        &spec(scenario),
        &Detected::assume("fake-acp", exe),
        &turn,
        options,
        tx,
    )
    .await
    .unwrap();
    Ran {
        outcome,
        events: collector.await.unwrap(),
    }
}

fn counting(decision: Decision) -> (Arc<AtomicUsize>, RunOptions) {
    let n = Arc::new(AtomicUsize::new(0));
    let seen = n.clone();
    let approver = FnApprover::new(move |req| {
        assert_eq!(req.origin, ToolOrigin::backend("fake-acp", "execute"));
        assert_eq!(req.tool, "bash");
        assert_eq!(req.input, json!({"command": "ls"}));
        seen.fetch_add(1, Ordering::SeqCst);
        decision.clone()
    });
    (n, RunOptions::default().approver(Arc::new(approver)))
}

/// The event kinds for one call, in order.
fn call_events(events: &[AgentEvent], call: &str) -> Vec<&'static str> {
    events
        .iter()
        .filter_map(|e| match e {
            AgentEvent::ToolCallStarted { call_id, .. } if call_id == call => Some("started"),
            AgentEvent::ToolCallReady { call_id, .. } if call_id == call => Some("ready"),
            AgentEvent::ApprovalRequested { request } if request.call_id == call => {
                Some("approval_requested")
            }
            AgentEvent::ApprovalResolved { call_id, .. } if call_id == call => {
                Some("approval_resolved")
            }
            AgentEvent::ToolInFlight { call_id, .. } if call_id == call => Some("in_flight"),
            AgentEvent::ToolStarted { call_id } if call_id == call => Some("running"),
            AgentEvent::ToolFinished { call_id, .. } if call_id == call => Some("finished"),
            _ => None,
        })
        .collect()
}

fn selected(id: &str) -> PermissionOutcome {
    serde_json::from_value(json!({"type": "selected", "option_id": id})).unwrap()
}

// ---------------------------------------------------------------- tests

async fn a_session_is_loaded_and_the_model_and_image_are_sent() {
    let dir = tempfile::tempdir().unwrap();
    let t = turn(dir.path())
        .model("fast-1")
        .image("shot.png")
        .resume("old-9");
    let ran = go("echo", t, RunOptions::default()).await;
    let image = format!("file://{}", dir.path().join("shot.png").display());
    assert_eq!(
        ran.text(),
        format!("prompt=do it model=fast-1 session=old-9 image={image}")
    );
    // The history session/load replays is not this turn's output.
    assert!(!ran.text().contains("OLD HISTORY"));
    assert!(ran.outcome.completed && !ran.outcome.failed);
    assert_eq!(ran.outcome.resumed, Some(true));
    assert_eq!(ran.outcome.session_id.as_deref(), Some("old-9"));
    assert_eq!(ran.events[0], AgentEvent::TurnStarted { turn: 1 });
    assert!(ran
        .events
        .iter()
        .any(|e| matches!(e, AgentEvent::Usage { turn, .. } if turn.total_tokens == 7)));
    assert_eq!(ran.last_stop(), Some(TurnStop::EndTurn));
}

async fn an_agent_that_cannot_load_gets_a_new_session() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "noload",
        turn(dir.path()).resume("old-9"),
        RunOptions::default(),
    )
    .await;
    assert_eq!(ran.outcome.resumed, Some(false));
    assert_eq!(ran.outcome.session_id.as_deref(), Some("new-1"));
    assert!(ran.text().contains("session=new-1"));
}

async fn resumable(scenario: &str, dir: &Path) -> (ResumeRun, Ran) {
    let exe = std::env::current_exe().unwrap();
    let (tx, mut rx) = mpsc::channel(16);
    let collector = tokio::spawn(async move {
        let mut out = Vec::new();
        while let Some(e) = rx.recv().await {
            out.push(e);
        }
        out
    });
    let mut s = spec(scenario);
    s.resume = serde_json::from_value(json!({"mode": "capture"})).unwrap();
    let conversation = Conversation::new(vec![
        Message::user("rename the crate"),
        Message::assistant("Renamed in Cargo.toml."),
    ])
    .last_message_id(2);
    let record = ResumeRecord::new("fake-acp", "old-9", dir).last_message_id(2);
    let ran = run_resumable(
        &s,
        &Detected::assume("fake-acp", exe),
        &turn(dir),
        &conversation,
        Some(&record),
        RunOptions::default(),
        tx,
    )
    .await
    .unwrap();
    let events = collector.await.unwrap();
    let outcome = ran.outcome.clone();
    (ran, Ran { outcome, events })
}

async fn a_session_that_cannot_be_loaded_gets_the_transcript() {
    for scenario in ["noload", "loadfail"] {
        let dir = tempfile::tempdir().unwrap();
        let (run, ran) = resumable(scenario, dir.path()).await;
        assert_eq!(run.report.verdict, ResumeVerdict::Resume, "{scenario}");
        assert_eq!(run.report.rejection, Some(RejectionSignal::Structured));
        assert!(run.report.auto_reseeded && run.report.transcript_sent);
        // One process: the client sent the fallback prompt itself.
        assert_eq!(run.report.runs, 1);
        assert_eq!(ran.outcome.resumed, Some(false));
        assert!(ran.outcome.completed && !ran.outcome.failed);
        let text = ran.text();
        assert!(text.contains("session=new-1"), "{text}");
        assert!(text.contains("<transcript>") && text.contains("rename the crate"));
        assert!(!text.contains("OLD HISTORY"));
        assert_eq!(
            ran.events[0],
            AgentEvent::SessionReseeded {
                backend: "fake-acp".into(),
                reasons: vec!["resume_rejected".into()]
            }
        );
        assert_eq!(run.record.unwrap().session_id, "new-1");
    }
}

async fn a_loaded_session_gets_only_the_new_message() {
    let dir = tempfile::tempdir().unwrap();
    let (run, ran) = resumable("echo", dir.path()).await;
    assert!(run.report.attempted && !run.report.auto_reseeded);
    assert_eq!(run.report.rejection, None);
    assert!(ran
        .text()
        .starts_with("prompt=do it model=default session=old-9"));
}

async fn a_steering_request_reaches_the_agent_mid_prompt() {
    let dir = tempfile::tempdir().unwrap();
    let mut s = spec("steer");
    s.steering = Steering::Rpc {
        method: "session/steer".into(),
    };
    s.validate().unwrap();
    let handle = SteerHandle::new();
    let steerer = handle.clone();
    let (tx, mut rx) = mpsc::channel(16);
    let collector = tokio::spawn(async move {
        let mut out = Vec::new();
        while let Some(e) = rx.recv().await {
            if e == (AgentEvent::TextDelta {
                text: "waiting".into(),
            }) {
                steerer.inject("use tabs").unwrap();
            }
            out.push(e);
        }
        out
    });
    let outcome = run(
        &s,
        &Detected::assume("fake-acp", std::env::current_exe().unwrap()),
        &turn(dir.path()),
        RunOptions::default().steer(handle.clone()),
        tx,
    )
    .await
    .unwrap();
    let ran = Ran {
        outcome,
        events: collector.await.unwrap(),
    };
    assert!(ran.outcome.completed && !ran.outcome.failed);
    assert_eq!(ran.text(), "waiting steered: use tabs");
    assert!(ran.events.contains(&AgentEvent::InputDelivered {
        text: "use tabs".into()
    }));
    assert_eq!(handle.inject("late"), Err(SteerRefused::RunTerminal));

    // Without a steering method the agent takes nothing mid-turn.
    let handle = SteerHandle::new();
    go(
        "echo",
        turn(dir.path()),
        RunOptions::default().steer(handle.clone()),
    )
    .await;
    assert_eq!(handle.inject("x"), Err(SteerRefused::RuntimeUnsupported));
}

async fn the_model_falls_back_to_set_model() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "set_model",
        turn(dir.path()).model("m2"),
        RunOptions::default(),
    )
    .await;
    assert!(ran.text().contains("model=m2"), "{}", ran.text());
    assert!(ran.outcome.completed);
}

async fn a_permission_request_reaches_the_approver() {
    let dir = tempfile::tempdir().unwrap();
    let (asked, options) = counting(Decision::Allow);
    let ran = go("permission", turn(dir.path()), options).await;
    assert_eq!(asked.load(Ordering::SeqCst), 1);
    assert_eq!(ran.text(), "chose once");
    assert_eq!(
        call_events(&ran.events, "t1"),
        [
            "started",
            "ready",
            "approval_requested",
            "approval_resolved",
            "running",
            "finished"
        ]
    );
    assert_eq!(ran.finished("t1").as_text(), "a.txt");
    let rec = &ran.outcome.approvals[0];
    assert!(rec.asked);
    assert_eq!(rec.outcome, selected("once"));
    assert_eq!(rec.options.len(), 3);
}

async fn a_denial_is_sent_as_the_reject_option() {
    let dir = tempfile::tempdir().unwrap();
    let (_, options) = counting(Decision::deny("not today"));
    let ran = go("permission", turn(dir.path()), options).await;
    assert_eq!(ran.text(), "chose reject");
    assert_eq!(ran.outcome.approvals[0].outcome, selected("reject"));
    // A denied call never runs.
    assert_eq!(
        call_events(&ran.events, "t1"),
        [
            "started",
            "ready",
            "approval_requested",
            "approval_resolved",
            "finished"
        ]
    );
    let result = ran.finished("t1");
    assert!(result.is_error);
    assert_eq!(result.as_text(), "User denied: not today");
}

async fn an_abort_cancels_the_turn() {
    let dir = tempfile::tempdir().unwrap();
    let (_, options) = counting(Decision::Abort);
    let ran = go("permission", turn(dir.path()), options).await;
    assert_eq!(
        ran.outcome.approvals[0].outcome,
        PermissionOutcome::Cancelled
    );
    assert_eq!(ran.last_stop(), Some(TurnStop::Aborted));
    assert!(ran.finished("t1").is_error);
    assert!(!ran.outcome.interrupted);
}

async fn unattended_allows_for_the_session_and_remembers_it() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "permission_twice",
        turn(dir.path()).posture(Posture::Unattended),
        RunOptions::default(),
    )
    .await;
    assert_eq!(ran.text(), "chose always,once");
    let [first, second] = &ran.outcome.approvals[..] else {
        panic!("{:?}", ran.outcome.approvals)
    };
    assert!(first.asked);
    assert_eq!(
        first.decision,
        Decision::AllowAlways {
            scope: ApprovalScope::Tool {
                name: "bash".into()
            }
        }
    );
    // The grant answered the second call; nobody was asked.
    assert!(!second.asked);
    assert_eq!(second.decision, Decision::Allow);
    assert_eq!(
        call_events(&ran.events, "t2"),
        ["started", "ready", "running", "finished"]
    );
}

async fn supervised_without_an_approver_denies() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("permission", turn(dir.path()), RunOptions::default()).await;
    assert_eq!(ran.text(), "chose reject");
    assert!(matches!(
        ran.outcome.approvals[0].decision,
        Decision::Deny { .. }
    ));
}

async fn no_fitting_option_fails_the_run_instead_of_hanging() {
    let dir = tempfile::tempdir().unwrap();
    let approver = FnApprover::new(|_| Decision::Allow);
    let ran = go(
        "noopt",
        turn(dir.path()),
        RunOptions::default().approver(Arc::new(approver)),
    )
    .await;
    assert!(ran.outcome.failed);
    assert!(!ran.outcome.completed);
    let (message, _) = ran.error().expect("an Error event");
    assert!(message.contains("no permission option"), "{message}");
    assert!(ran.outcome.approvals[0].failure.is_some());
    assert_eq!(
        ran.outcome.approvals[0].outcome,
        PermissionOutcome::Cancelled
    );
    // The row that was shown is closed.
    assert!(ran.finished("t1").is_error);
}

async fn an_unclosed_tool_call_is_closed_at_turn_end() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("unclosed", turn(dir.path()), RunOptions::default()).await;
    assert_eq!(
        call_events(&ran.events, "t1"),
        ["started", "ready", "running", "finished"]
    );
    let result = ran.finished("t1");
    assert!(result.is_error);
    assert_eq!(result.display.as_ref().unwrap()["host_synthesized"], true);
    assert_eq!(ran.last_stop(), Some(TurnStop::EndTurn));
    // The synthesized close comes before the turn ends.
    let closed = ran
        .events
        .iter()
        .position(|e| matches!(e, AgentEvent::ToolFinished { .. }))
        .unwrap();
    let ended = ran
        .events
        .iter()
        .position(|e| matches!(e, AgentEvent::TurnFinished { .. }))
        .unwrap();
    assert!(closed < ended);
}

async fn the_watchdog_fires_after_silence() {
    let dir = tempfile::tempdir().unwrap();
    let started = Instant::now();
    let options =
        RunOptions::default().acp(AcpSettings::default().silence_limit(Duration::from_millis(500)));
    let ran = go("silent", turn(dir.path()), options).await;
    assert!(started.elapsed() < Duration::from_millis(2500));
    assert!(ran.outcome.failed);
    let (message, retryable) = ran.error().expect("an Error event");
    assert!(message.contains("idle timeout"), "{message}");
    assert!(retryable);
}

async fn each_line_resets_the_watchdog() {
    let dir = tempfile::tempdir().unwrap();
    // 1.2 s of work, a line every 300 ms, a 700 ms limit.
    let options =
        RunOptions::default().acp(AcpSettings::default().silence_limit(Duration::from_millis(700)));
    let ran = go("slow", turn(dir.path()), options).await;
    assert!(ran.outcome.completed, "{:#?}", ran.events);
    assert_eq!(ran.text(), "....");
}

async fn the_watchdog_can_be_disabled() {
    let dir = tempfile::tempdir().unwrap();
    let options = RunOptions::default().acp(AcpSettings::default().silence_limit(Duration::ZERO));
    let ran = go("slow", turn(dir.path()), options).await;
    assert!(ran.outcome.completed);
}

async fn cancelling_sends_session_cancel() {
    let dir = tempfile::tempdir().unwrap();
    let token = CancellationToken::new();
    let trigger = token.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(300)).await;
        trigger.cancel();
    });
    let ran = go(
        "cancel",
        turn(dir.path()),
        RunOptions::default().cancel(token),
    )
    .await;
    assert!(ran.outcome.interrupted);
    assert_eq!(ran.last_stop(), Some(TurnStop::Interrupted));
    // The agent answered the cancel; it was not killed.
    assert_eq!(ran.outcome.exit.code, Some(0));
}

async fn client_methods_we_do_not_offer_are_refused() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("fs", turn(dir.path()), RunOptions::default()).await;
    assert_eq!(ran.text(), "fs error -32601");
}

async fn an_overloaded_agent_error_is_retryable() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("overloaded", turn(dir.path()), RunOptions::default()).await;
    assert!(ran.outcome.failed);
    let (message, retryable) = ran.error().unwrap();
    assert!(message.contains("Overloaded"), "{message}");
    assert!(retryable);
}

async fn a_crash_reports_stderr() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("crash", turn(dir.path()), RunOptions::default()).await;
    assert!(ran.outcome.failed);
    let (message, retryable) = ran.error().unwrap();
    assert!(message.contains("out of cheese"), "{message}");
    assert!(!retryable);
    assert_eq!(ran.outcome.exit.code, Some(3));
}

// ---------------------------------------------------------------- runner

type Test = fn() -> std::pin::Pin<Box<dyn std::future::Future<Output = ()>>>;

macro_rules! tests {
    ($($name:ident),* $(,)?) => {
        &[$((stringify!($name), (|| Box::pin($name())) as Test)),*]
    };
}

fn main() {
    if let Ok(scenario) = std::env::var("FAKE_ACP_SCENARIO") {
        let agent = Agent {
            lines: std::io::stdin().lock().lines(),
            model: None,
        };
        agent.run(&scenario);
        return;
    }

    let all: &[(&str, Test)] = tests![
        a_session_is_loaded_and_the_model_and_image_are_sent,
        an_agent_that_cannot_load_gets_a_new_session,
        a_session_that_cannot_be_loaded_gets_the_transcript,
        a_loaded_session_gets_only_the_new_message,
        a_steering_request_reaches_the_agent_mid_prompt,
        the_model_falls_back_to_set_model,
        a_permission_request_reaches_the_approver,
        a_denial_is_sent_as_the_reject_option,
        an_abort_cancels_the_turn,
        unattended_allows_for_the_session_and_remembers_it,
        supervised_without_an_approver_denies,
        no_fitting_option_fails_the_run_instead_of_hanging,
        an_unclosed_tool_call_is_closed_at_turn_end,
        the_watchdog_fires_after_silence,
        each_line_resets_the_watchdog,
        the_watchdog_can_be_disabled,
        cancelling_sends_session_cancel,
        client_methods_we_do_not_offer_are_refused,
        an_overloaded_agent_error_is_retryable,
        a_crash_reports_stderr,
    ];
    let filters: Vec<String> = std::env::args()
        .skip(1)
        .filter(|a| !a.starts_with('-'))
        .collect();
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let mut ran = 0;
    for (name, test) in all {
        if !filters.is_empty() && !filters.iter().any(|f| name.contains(f.as_str())) {
            continue;
        }
        let started = Instant::now();
        rt.block_on(async {
            tokio::time::timeout(Duration::from_secs(30), test())
                .await
                .unwrap_or_else(|_| panic!("{name} timed out"));
        });
        println!("test {name} ... ok ({:?})", started.elapsed());
        ran += 1;
    }
    println!("\ntest result: ok. {ran} passed");
}
