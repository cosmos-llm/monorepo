//! The pi RPC driver end to end against a scripted fake `pi --mode rpc`.
//!
//! Run with `FAKE_PI_SCENARIO` set, this test binary is pi: it reads
//! commands on stdin and writes responses and events on stdout following
//! the scenario. It has no harness, so nothing else is printed on stdout.

use std::io::{BufRead, Write};
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use cosmos_llm::CancellationToken;
use cosmos_llm_backend::{
    run, BackendSpec, Detected, DriverSettings, Posture, RunOptions, RunOutcome, SteerHandle, Turn,
};
use cosmos_llm_tool::human_input::{FnAsker, HumanInputGate, InputKind, UserAnswer};
use cosmos_llm_tool::{AgentEvent, TurnStop};
use serde_json::{json, Value};
use tokio::sync::mpsc;

// ---------------------------------------------------------------- the fake pi

struct Pi {
    lines: std::io::Lines<std::io::StdinLock<'static>>,
}

fn send(v: &Value) {
    let mut out = std::io::stdout().lock();
    writeln!(out, "{v}").unwrap();
    out.flush().unwrap();
}

fn ok(cmd: &Value, data: Value) {
    send(
        &json!({"id": cmd["id"], "type": "response", "command": cmd["type"], "success": true, "data": data}),
    );
}

fn say(text: &str) {
    send(
        &json!({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "contentIndex": 0, "delta": text}}),
    );
}

fn usage() -> Value {
    json!({"input": 9, "output": 3, "cacheRead": 1, "cacheWrite": 0, "totalTokens": 12, "cost": {"total": 0.002}})
}

fn end_turn(reason: &str) {
    send(
        &json!({"type": "turn_end", "message": {"role": "assistant", "usage": usage(), "stopReason": reason}, "toolResults": []}),
    );
}

impl Pi {
    fn next(&mut self) -> Option<Value> {
        let line = self.lines.next()?.ok()?;
        Some(serde_json::from_str(&line).expect("host sent bad JSON"))
    }

    fn expect(&mut self, kind: &str) -> Value {
        let m = self.next().expect("host went away");
        assert_eq!(m["type"], kind, "{m}");
        m
    }

    /// Asks a dialog and returns the host's answer.
    fn dialog(&mut self, v: Value) -> Value {
        send(&v);
        let m = self.expect("extension_ui_response");
        assert_eq!(m["id"], v["id"]);
        m
    }

    fn run(mut self, scenario: &str) {
        let mut session = "/s/new.jsonl".to_owned();
        let mut first = self.next().expect("no command");
        if first["type"] == "switch_session" {
            let path = first["sessionPath"].as_str().unwrap().to_owned();
            if scenario == "resume-fail" {
                send(
                    &json!({"id": first["id"], "type": "response", "command": "switch_session", "success": false, "error": "no such session"}),
                );
            } else {
                session = path;
                ok(&first, json!({"cancelled": false}));
            }
            first = self.next().unwrap();
        }
        assert_eq!(first["type"], "prompt", "{first}");
        let prompt = first["message"].as_str().unwrap().to_owned();
        if scenario == "reject" {
            send(
                &json!({"id": first["id"], "type": "response", "command": "prompt", "success": false, "error": "model not found"}),
            );
            while self.next().is_some() {}
            return;
        }
        ok(&first, json!({"disposition": "started"}));
        let state = self.expect("get_state");
        ok(
            &state,
            json!({"sessionFile": session, "sessionId": "abc", "isStreaming": true}),
        );

        // Accepted is not finished: the run only starts now.
        std::thread::sleep(Duration::from_millis(100));
        send(&json!({"type": "agent_start"}));
        send(&json!({"type": "turn_start"}));
        let images = first["images"].as_array().map_or(0, Vec::len);
        let image_data = first["images"][0]["data"].as_str().unwrap_or("").to_owned();
        match scenario {
            "turn" | "resume" | "resume-fail" => {
                say(&format!(
                    "prompt={prompt} images={images} data={image_data};"
                ));
                let call = json!({"type": "toolCall", "id": "c1", "name": "read", "arguments": {"path": "a.rs"}});
                send(
                    &json!({"type": "message_update", "assistantMessageEvent": {"type": "toolcall_start", "contentIndex": 1, "id": "c1", "toolName": "read"}}),
                );
                send(
                    &json!({"type": "message_update", "assistantMessageEvent": {"type": "toolcall_end", "contentIndex": 1, "toolCall": call}}),
                );
                end_turn("toolUse");
                send(
                    &json!({"type": "tool_execution_start", "toolCallId": "c1", "toolName": "read", "args": {"path": "a.rs"}}),
                );
                send(
                    &json!({"type": "tool_execution_end", "toolCallId": "c1", "toolName": "read", "result": {"content": [{"type": "text", "text": "fn main() {}"}]}, "isError": false}),
                );
                send(&json!({"type": "turn_start"}));
                say("done");
                end_turn("stop");
            }
            "ui" => {
                let c = self.dialog(json!({"type": "extension_ui_request", "id": "u1", "method": "confirm", "title": "Clear?", "message": "All lost."}));
                send(
                    &json!({"type": "extension_ui_request", "id": "n1", "method": "notify", "message": "fyi"}),
                );
                let s = self.dialog(json!({"type": "extension_ui_request", "id": "u2", "method": "select", "title": "Pick", "options": ["red", "blue"]}));
                let i = self.dialog(json!({"type": "extension_ui_request", "id": "u3", "method": "input", "title": "Name?"}));
                say(&format!("confirm={} select={} input={}", c, s, i));
                end_turn("stop");
            }
            "cancel" => {
                say("working");
                let clear = self.expect("clear_queue");
                ok(&clear, json!({"steering": [], "followUp": []}));
                let abort = self.expect("abort");
                end_turn("aborted");
                send(&json!({"type": "agent_end", "messages": []}));
                ok(&abort, Value::Null);
                while self.next().is_some() {}
                return;
            }
            "steer" => {
                say("waiting");
                let m = self.expect("steer");
                ok(&m, json!({"disposition": "queued"}));
                say(&format!(" steered={}", m["message"].as_str().unwrap()));
                end_turn("stop");
            }
            "retry" => {
                send(
                    &json!({"type": "turn_end", "message": {"role": "assistant", "stopReason": "error", "errorMessage": "529 overloaded"}}),
                );
                send(&json!({"type": "agent_end", "willRetry": true}));
                send(
                    &json!({"type": "auto_retry_start", "attempt": 1, "maxAttempts": 3, "delayMs": 10, "errorMessage": "529 overloaded"}),
                );
                send(&json!({"type": "turn_start"}));
                say("recovered");
                end_turn("stop");
                send(&json!({"type": "auto_retry_end", "success": true, "attempt": 1}));
            }
            "linger" | "stubborn" => {
                say("done");
                end_turn("stop");
                send(&json!({"type": "agent_end", "messages": []}));
                if scenario == "stubborn" {
                    // SAFETY: setting a signal disposition to SIG_IGN.
                    unsafe {
                        libc::signal(libc::SIGTERM, libc::SIG_IGN);
                    }
                }
                // pi stays up after agent_end and ignores stdin closing here.
                std::thread::sleep(Duration::from_secs(30));
                return;
            }
            other => panic!("unknown scenario {other}"),
        }
        send(&json!({"type": "agent_end", "messages": []}));
        send(&json!({"type": "agent_settled", "aborted": false}));
        while self.next().is_some() {}
    }
}

// ---------------------------------------------------------------- helpers

fn spec(scenario: &str) -> BackendSpec {
    let s: BackendSpec = serde_json::from_value(json!({
        "id": "fake-pi",
        "bins": ["fake-pi"],
        "args": [{"args": ["--mode", "rpc"]}],
        "prompt_delivery": {"methods": ["protocol"]},
        "stream_format": "pi_rpc",
        "approvals": "none",
        "resume": {"mode": "capture"},
        "steering": {"type": "rpc", "method": "steer"},
        "env": {"FAKE_PI_SCENARIO": scenario}
    }))
    .unwrap();
    s.validate().unwrap();
    s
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

    fn stops(&self) -> Vec<TurnStop> {
        self.events
            .iter()
            .filter_map(|e| match e {
                AgentEvent::TurnFinished { stop, .. } => Some(*stop),
                _ => None,
            })
            .collect()
    }
}

fn turn(dir: &Path) -> Turn {
    Turn::new("do it", dir).posture(Posture::Unattended)
}

async fn go_with(
    scenario: &str,
    turn: Turn,
    options: RunOptions,
    on_text: impl Fn(&str) + Send + 'static,
) -> Ran {
    let exe = std::env::current_exe().unwrap();
    let (tx, mut rx) = mpsc::channel(16);
    let collector = tokio::spawn(async move {
        let mut out = Vec::new();
        while let Some(e) = rx.recv().await {
            if let AgentEvent::TextDelta { text } = &e {
                on_text(text);
            }
            out.push(e);
        }
        out
    });
    let outcome = run(
        &spec(scenario),
        &Detected::assume("fake-pi", exe),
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

async fn go(scenario: &str, turn: Turn, options: RunOptions) -> Ran {
    go_with(scenario, turn, options, |_| {}).await
}

fn quick() -> RunOptions {
    RunOptions::default().driver(
        DriverSettings::default()
            .exit_grace(Duration::from_millis(300))
            .term_grace(Duration::from_millis(300)),
    )
}

// ---------------------------------------------------------------- tests

async fn an_accepted_prompt_runs_until_agent_end() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("shot.png"), b"foo").unwrap();
    let ran = go(
        "turn",
        turn(dir.path()).image("shot.png"),
        RunOptions::default(),
    )
    .await;
    // The events after `success: true` arrived, so the reply did not end it.
    assert_eq!(ran.text(), "prompt=do it images=1 data=Zm9v;done");
    assert!(ran.outcome.completed && !ran.outcome.failed);
    assert_eq!(ran.outcome.session_id.as_deref(), Some("/s/new.jsonl"));
    assert_eq!(ran.stops(), [TurnStop::ToolUse, TurnStop::EndTurn]);
    assert!(ran.events.iter().any(|e| matches!(e, AgentEvent::ToolFinished { call_id, result } if call_id == "c1" && result.as_text() == "fn main() {}")));
    assert!(ran
        .events
        .iter()
        .any(|e| matches!(e, AgentEvent::Usage { total, .. } if total.total_tokens == 24)));
    // pi exits when stdin closes; no signal was needed.
    assert_eq!(ran.outcome.exit.code, Some(0));
}

async fn a_rejected_prompt_fails_the_run() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("reject", turn(dir.path()), RunOptions::default()).await;
    assert!(ran.outcome.failed && !ran.outcome.completed);
    assert!(ran.events.iter().any(|e| matches!(e, AgentEvent::Error { message, .. } if message.contains("prompt rejected: model not found"))));
}

async fn dialogs_get_their_defaults_without_a_gate() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("ui", turn(dir.path()), RunOptions::default()).await;
    let text = ran.text();
    assert!(text.contains(r#""confirmed":true"#), "{text}");
    assert!(text.contains(r#""value":"red""#), "{text}");
    // Key order depends on serde_json's `preserve_order`, which another
    // crate in the build may turn on.
    let input = text.split("input=").nth(1).unwrap_or_default();
    assert!(input.contains(r#""cancelled":true"#), "{text}");
    // Three questions, each requested and resolved or failed; notify is not one.
    let asked = ran
        .events
        .iter()
        .filter(|e| matches!(e, AgentEvent::InputRequested { .. }))
        .count();
    assert_eq!(asked, 3);
}

async fn dialogs_go_through_the_gate() {
    let dir = tempfile::tempdir().unwrap();
    let asker = FnAsker::new(|req| match req.kind {
        InputKind::Confirmation => UserAnswer::answered(json!(false)),
        InputKind::Choice => UserAnswer::answered(json!("blue")),
        _ => UserAnswer::answered(json!("Ada")),
    });
    let gate = Arc::new(HumanInputGate::new(Arc::new(asker)));
    let ran = go("ui", turn(dir.path()), RunOptions::default().input(gate)).await;
    let text = ran.text();
    assert!(text.contains(r#""confirmed":false"#), "{text}");
    assert!(text.contains(r#""value":"blue""#), "{text}");
    assert!(text.contains(r#""value":"Ada""#), "{text}");
}

async fn cancelling_clears_the_queue_and_aborts() {
    let dir = tempfile::tempdir().unwrap();
    let token = CancellationToken::new();
    let t = token.clone();
    let ran = go_with(
        "cancel",
        turn(dir.path()),
        RunOptions::default().cancel(token),
        move |_| t.cancel(),
    )
    .await;
    assert!(ran.outcome.interrupted);
    assert_eq!(ran.stops().last(), Some(&TurnStop::Interrupted));
}

async fn a_stored_session_is_switched_to() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "resume",
        turn(dir.path()).resume("/s/old.jsonl"),
        RunOptions::default(),
    )
    .await;
    assert_eq!(ran.outcome.resumed, Some(true));
    assert_eq!(ran.outcome.session_id.as_deref(), Some("/s/old.jsonl"));
}

async fn a_refused_switch_keeps_the_new_session() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "resume-fail",
        turn(dir.path()).resume("/s/old.jsonl"),
        RunOptions::default(),
    )
    .await;
    assert_eq!(ran.outcome.resumed, Some(false));
    assert_eq!(ran.outcome.session_id.as_deref(), Some("/s/new.jsonl"));
    assert!(ran.outcome.completed);
}

async fn a_steered_message_is_sent_as_steer() {
    let dir = tempfile::tempdir().unwrap();
    let handle = SteerHandle::new();
    let h = handle.clone();
    let ran = go_with(
        "steer",
        turn(dir.path()),
        RunOptions::default().steer(handle),
        move |text| {
            if text == "waiting" {
                h.inject("use tabs").unwrap();
            }
        },
    )
    .await;
    assert!(ran.text().ends_with(" steered=use tabs"), "{}", ran.text());
    assert!(ran
        .events
        .iter()
        .any(|e| matches!(e, AgentEvent::InputDelivered { text } if text == "use tabs")));
}

async fn a_retried_error_is_not_a_failure() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("retry", turn(dir.path()), RunOptions::default()).await;
    assert!(
        ran.outcome.completed && !ran.outcome.failed,
        "{:#?}",
        ran.events
    );
    assert!(ran.text().contains("recovered"));
}

async fn a_lingering_pi_gets_sigterm() {
    let dir = tempfile::tempdir().unwrap();
    let started = Instant::now();
    let ran = go("linger", turn(dir.path()), quick()).await;
    assert!(ran.outcome.completed && !ran.outcome.failed);
    assert_eq!(ran.outcome.exit.signal, Some(15));
    assert!(started.elapsed() < Duration::from_secs(10));
}

async fn a_pi_that_ignores_sigterm_is_killed() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("stubborn", turn(dir.path()), quick()).await;
    assert!(ran.outcome.completed);
    assert_eq!(ran.outcome.exit.signal, Some(9));
}

// ---------------------------------------------------------------- runner

type Test = fn() -> std::pin::Pin<Box<dyn std::future::Future<Output = ()>>>;

macro_rules! tests {
    ($($name:ident),* $(,)?) => {
        &[$((stringify!($name), (|| Box::pin($name())) as Test)),*]
    };
}

fn main() {
    if let Ok(scenario) = std::env::var("FAKE_PI_SCENARIO") {
        let pi = Pi {
            lines: std::io::stdin().lock().lines(),
        };
        pi.run(&scenario);
        return;
    }
    let all: &[(&str, Test)] = tests![
        an_accepted_prompt_runs_until_agent_end,
        a_rejected_prompt_fails_the_run,
        dialogs_get_their_defaults_without_a_gate,
        dialogs_go_through_the_gate,
        cancelling_clears_the_queue_and_aborts,
        a_stored_session_is_switched_to,
        a_refused_switch_keeps_the_new_session,
        a_steered_message_is_sent_as_steer,
        a_retried_error_is_not_a_failure,
        a_lingering_pi_gets_sigterm,
        a_pi_that_ignores_sigterm_is_killed,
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
