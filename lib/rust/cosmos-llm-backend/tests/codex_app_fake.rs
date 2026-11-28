//! The Codex app-server driver end to end against a scripted fake server.
//!
//! Run with `FAKE_CODEX_SCENARIO` set, this test binary is the server: it
//! speaks the app-server protocol on stdin/stdout following the scenario.
//! It has no harness, so nothing else is printed on stdout. Pass a
//! substring to run only the tests whose names match.

use std::io::{BufRead, Write};
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use cosmos_llm::CancellationToken;
use cosmos_llm_backend::{
    run, BackendSpec, Detected, DriverSettings, Posture, RunOptions, RunOutcome, Turn,
};
use cosmos_llm_tool::{AgentEvent, Decision, FnApprover, ToolOrigin, TurnStop};
use serde_json::{json, Value};
use tokio::sync::mpsc;

// ---------------------------------------------------------------- the server

struct Server {
    lines: std::io::Lines<std::io::StdinLock<'static>>,
    next_id: u64,
}

fn send(v: &Value) {
    let mut out = std::io::stdout().lock();
    writeln!(out, "{v}").unwrap();
    out.flush().unwrap();
}

fn note(method: &str, params: Value) {
    send(&json!({"method": method, "params": params}));
}

fn say(text: &str) {
    note(
        "item/agentMessage/delta",
        json!({"threadId": "thr-new", "turnId": "turn-1", "itemId": "msg", "delta": text}),
    );
}

impl Server {
    fn next(&mut self) -> Option<Value> {
        let line = self.lines.next()?.ok()?;
        Some(serde_json::from_str(&line).expect("client sent bad JSON"))
    }

    /// The next request (skipping notifications and responses).
    fn request(&mut self) -> Value {
        loop {
            let m = self.next().expect("client went away");
            if m.get("id").is_some() && m.get("method").is_some() {
                return m;
            }
        }
    }

    fn expect(&mut self, method: &str) -> Value {
        let m = self.request();
        assert_eq!(m["method"], method, "{m}");
        m
    }

    fn ask(&mut self, method: &str, params: Value) -> Value {
        self.next_id += 1;
        let id = 1000 + self.next_id;
        send(&json!({"id": id, "method": method, "params": params}));
        loop {
            let m = self.next().expect("client went away");
            if m["id"] == json!(id) && m.get("method").is_none() {
                return m;
            }
        }
    }

    fn turn_completed(status: &str) {
        note(
            "thread/tokenUsage/updated",
            json!({"threadId": "thr-new", "turnId": "turn-1", "tokenUsage": {"total": {"totalTokens": 12, "inputTokens": 8, "outputTokens": 4, "cachedInputTokens": 2, "cacheWriteInputTokens": 0, "reasoningOutputTokens": 1}, "last": {}}}),
        );
        note(
            "turn/completed",
            json!({"threadId": "thr-new", "turn": {"id": "turn-1", "status": status, "error": null}}),
        );
    }

    fn run(mut self, scenario: &str) {
        let init = self.expect("initialize");
        let version = if scenario == "old" {
            "0.100.0"
        } else {
            "0.153.4"
        };
        send(
            &json!({"id": init["id"], "result": {"userAgent": format!("codex_cli_rs/{version} (Linux) fake")}}),
        );
        let (mut unarchives, mut resumes) = (0, 0);
        let mut thread = "thr-new".to_owned();
        let start = loop {
            let m = self.request();
            match m["method"].as_str().unwrap() {
                "thread/resume" => {
                    resumes += 1;
                    let id = m["params"]["threadId"].as_str().unwrap().to_owned();
                    let archived = match scenario {
                        "archived" | "unarchive-slow" => true,
                        "archived-once" => unarchives == 0,
                        "resume" => false,
                        _ => {
                            send(
                                &json!({"id": m["id"], "error": {"code": -32600, "message": "no rollout found"}}),
                            );
                            continue;
                        }
                    };
                    if archived {
                        send(
                            &json!({"id": m["id"], "error": {"code": -32600, "message": format!("session {id} is archived. Run `codex unarchive {id}` to unarchive it first.")}}),
                        );
                    } else {
                        thread = id.clone();
                        send(&json!({"id": m["id"], "result": {"thread": {"id": id}}}));
                    }
                }
                "thread/unarchive" => {
                    unarchives += 1;
                    if scenario == "unarchive-slow" {
                        // Never answers.
                        continue;
                    }
                    send(&json!({"id": m["id"], "result": {}}));
                }
                "thread/start" => {
                    let p = &m["params"];
                    let patches =
                        p["config"]["features.apply_patch_streaming_events"] == json!(true);
                    send(&json!({"id": m["id"], "result": {"thread": {"id": "thr-new"}}}));
                    note("thread/started", json!({"thread": {"id": "thr-new"}}));
                    break json!({"policy": p["approvalPolicy"], "sandbox": p["sandbox"], "model": p["model"], "patches": patches});
                }
                "turn/start" => break json!({"turn_start": m}),
                other => panic!("unexpected {other}"),
            }
        };
        let turn_start = match start.get("turn_start") {
            Some(m) => m.clone(),
            None => self.expect("turn/start"),
        };
        let input = &turn_start["params"]["input"];
        send(
            &json!({"id": turn_start["id"], "result": {"turn": {"id": "turn-1", "status": "inProgress"}}}),
        );
        note(
            "turn/started",
            json!({"threadId": thread, "turn": {"id": "turn-1"}}),
        );

        match scenario {
            "turn" | "deny" => {
                say(&format!(
                    "prompt={} policy={} sandbox={} model={} patches={};",
                    input[0]["text"].as_str().unwrap(),
                    start["policy"],
                    start["sandbox"],
                    start["model"],
                    start["patches"]
                ));
                let answer = self.ask(
                    "item/commandExecution/requestApproval",
                    json!({"threadId": thread, "turnId": "turn-1", "itemId": "cmd-1", "command": "ls", "cwd": "/repo", "reason": "list files"}),
                );
                let decision = answer["result"]["decision"].as_str().unwrap().to_owned();
                if decision == "accept" {
                    note(
                        "item/started",
                        json!({"item": {"type": "commandExecution", "id": "cmd-1", "command": "ls", "status": "inProgress"}}),
                    );
                    note(
                        "item/commandExecution/outputDelta",
                        json!({"itemId": "cmd-1", "delta": "a.rs\n"}),
                    );
                    note(
                        "item/completed",
                        json!({"item": {"type": "commandExecution", "id": "cmd-1", "command": "ls", "status": "completed", "aggregatedOutput": "a.rs\n", "exitCode": 0}}),
                    );
                } else {
                    note(
                        "item/completed",
                        json!({"item": {"type": "commandExecution", "id": "cmd-1", "command": "ls", "status": "declined"}}),
                    );
                }
                // A request this client does not offer is refused.
                let refused = self.ask("item/tool/requestUserInput", json!({"itemId": "q"}));
                say(&format!(
                    " decision={decision} refused={}",
                    refused["error"]["code"]
                ));
                Self::turn_completed("completed");
            }
            "cancel" => {
                say("working");
                let m = self.expect("turn/interrupt");
                send(&json!({"id": m["id"], "result": {}}));
                say(&format!(
                    " interrupt={}/{}",
                    m["params"]["threadId"].as_str().unwrap(),
                    m["params"]["turnId"].as_str().unwrap()
                ));
                Self::turn_completed("interrupted");
            }
            "linger" => {
                say("done");
                Self::turn_completed("completed");
                // Ignores stdin closing; only a signal ends it.
                std::thread::sleep(Duration::from_secs(30));
            }
            _ => {
                say(&format!(
                    "thread={thread} resumes={resumes} unarchives={unarchives} patches={} prompt={}",
                    start.get("patches").cloned().unwrap_or(Value::Null),
                    input[0]["text"].as_str().unwrap()
                ));
                Self::turn_completed("completed");
            }
        }
        // Exit once the client closes stdin.
        while self.next().is_some() {}
    }
}

// ---------------------------------------------------------------- helpers

fn spec(scenario: &str) -> BackendSpec {
    let s: BackendSpec = serde_json::from_value(json!({
        "id": "fake-codex",
        "bins": ["fake-codex"],
        "args": [{"args": ["app-server"]}],
        "prompt_delivery": {"methods": ["protocol"]},
        "stream_format": "codex_app_server",
        "approvals": "routed",
        "resume": {"mode": "capture"},
        "env": {"FAKE_CODEX_SCENARIO": scenario}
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

    fn last_stop(&self) -> Option<TurnStop> {
        self.events.iter().rev().find_map(|e| match e {
            AgentEvent::TurnFinished { stop, .. } => Some(*stop),
            _ => None,
        })
    }

    fn kinds(&self, call: &str) -> Vec<&'static str> {
        self.events
            .iter()
            .filter_map(|e| match e {
                AgentEvent::ToolCallReady { call_id, .. } if call_id == call => Some("ready"),
                AgentEvent::ApprovalRequested { request } if request.call_id == call => {
                    Some("approval_requested")
                }
                AgentEvent::ApprovalResolved { call_id, .. } if call_id == call => {
                    Some("approval_resolved")
                }
                AgentEvent::ToolStarted { call_id } if call_id == call => Some("running"),
                AgentEvent::ToolOutputDelta { call_id, .. } if call_id == call => Some("output"),
                AgentEvent::ToolFinished { call_id, .. } if call_id == call => Some("finished"),
                _ => None,
            })
            .collect()
    }
}

async fn go_with(
    scenario: &str,
    turn: Turn,
    options: RunOptions,
    on_text: Option<CancellationToken>,
) -> Ran {
    let exe = std::env::current_exe().unwrap();
    let (tx, mut rx) = mpsc::channel(16);
    let collector = tokio::spawn(async move {
        let mut out = Vec::new();
        while let Some(e) = rx.recv().await {
            if let (Some(t), AgentEvent::TextDelta { .. }) = (&on_text, &e) {
                t.cancel();
            }
            out.push(e);
        }
        out
    });
    let outcome = run(
        &spec(scenario),
        &Detected::assume("fake-codex", exe),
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
    go_with(scenario, turn, options, None).await
}

fn turn(dir: &Path) -> Turn {
    Turn::new("do it", dir)
}

fn approving(decision: Decision) -> RunOptions {
    let approver = FnApprover::new(move |req| {
        assert_eq!(
            req.origin,
            ToolOrigin::backend("fake-codex", "command_execution")
        );
        assert_eq!(req.tool, "bash");
        assert_eq!(req.input, json!({"command": "ls", "cwd": "/repo"}));
        assert_eq!(req.preview, Some(json!({"reason": "list files"})));
        decision.clone()
    });
    RunOptions::default().approver(Arc::new(approver))
}

// ---------------------------------------------------------------- tests

async fn a_supervised_turn_routes_its_approval_to_us() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "turn",
        turn(dir.path()).model("gpt-x"),
        approving(Decision::Allow),
    )
    .await;
    let text = ran.text();
    assert!(
        text.starts_with(
            "prompt=do it policy=\"untrusted\" sandbox=\"workspace-write\" model=\"gpt-x\" patches=true;"
        ),
        "{text}"
    );
    assert!(text.ends_with(" decision=accept refused=-32601"), "{text}");
    assert_eq!(
        ran.kinds("cmd-1"),
        [
            "ready",
            "approval_requested",
            "approval_resolved",
            "running",
            "output",
            "finished"
        ]
    );
    assert!(ran.outcome.completed && !ran.outcome.failed);
    assert_eq!(ran.outcome.session_id.as_deref(), Some("thr-new"));
    assert!(ran
        .events
        .iter()
        .any(|e| matches!(e, AgentEvent::Usage { turn, .. } if turn.total_tokens == 12 && turn.cache_read_tokens == 2)));
    assert_eq!(ran.last_stop(), Some(TurnStop::EndTurn));
    assert_eq!(ran.outcome.exit.code, Some(0));
}

async fn a_denial_is_declined_and_the_row_closes_with_it() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "deny",
        turn(dir.path()),
        approving(Decision::deny("not here")),
    )
    .await;
    assert!(ran.text().contains("decision=decline"));
    let result = ran
        .events
        .iter()
        .find_map(|e| match e {
            AgentEvent::ToolFinished { call_id, result } if call_id == "cmd-1" => Some(result),
            _ => None,
        })
        .unwrap();
    assert!(result.is_error);
    assert_eq!(result.as_text(), "User denied: not here");
    assert!(!ran.kinds("cmd-1").contains(&"running"));
}

async fn supervised_without_an_approver_declines() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("deny", turn(dir.path()), RunOptions::default()).await;
    assert!(ran.text().contains("decision=decline"), "{}", ran.text());
}

async fn unattended_threads_never_ask() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "turn",
        turn(dir.path()).posture(Posture::Unattended),
        RunOptions::default(),
    )
    .await;
    assert!(ran
        .text()
        .contains("policy=\"never\" sandbox=\"danger-full-access\""));
}

async fn an_old_server_gets_no_patch_previews() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go("old", turn(dir.path()), RunOptions::default()).await;
    assert!(ran.outcome.completed, "{:#?}", ran.events);
    // `old` takes the plain path and reports what thread/start asked.
    assert!(ran
        .text()
        .contains("thread=thr-new resumes=0 unarchives=0 patches=false"));
}

async fn cancelling_interrupts_the_turn() {
    let dir = tempfile::tempdir().unwrap();
    let token = CancellationToken::new();
    let ran = go_with(
        "cancel",
        turn(dir.path()),
        RunOptions::default().cancel(token.clone()),
        Some(token),
    )
    .await;
    assert!(ran.outcome.interrupted);
    assert!(
        ran.text().contains("interrupt=thr-new/turn-1"),
        "{}",
        ran.text()
    );
    assert_eq!(ran.last_stop(), Some(TurnStop::Interrupted));
}

async fn a_stored_thread_is_resumed() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "resume",
        turn(dir.path()).resume("thr-old"),
        RunOptions::default(),
    )
    .await;
    assert_eq!(ran.outcome.resumed, Some(true));
    assert_eq!(ran.outcome.session_id.as_deref(), Some("thr-old"));
    assert!(ran.text().contains("thread=thr-old resumes=1 unarchives=0"));
}

async fn an_archived_thread_is_unarchived_once_then_resumed() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "archived-once",
        turn(dir.path()).resume("thr-old"),
        RunOptions::default(),
    )
    .await;
    assert_eq!(ran.outcome.resumed, Some(true));
    assert!(
        ran.text().contains("thread=thr-old resumes=2 unarchives=1"),
        "{}",
        ran.text()
    );
}

async fn a_thread_still_archived_after_unarchiving_is_given_up() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "archived",
        turn(dir.path()).resume("thr-old"),
        RunOptions::default(),
    )
    .await;
    assert_eq!(ran.outcome.resumed, Some(false));
    assert_eq!(ran.outcome.session_id.as_deref(), Some("thr-new"));
    assert!(
        ran.text().contains("thread=thr-new resumes=2 unarchives=1"),
        "{}",
        ran.text()
    );
    assert!(ran.outcome.completed);
}

async fn a_slow_unarchive_times_out_and_is_given_up() {
    let dir = tempfile::tempdir().unwrap();
    let started = Instant::now();
    let ran = go(
        "unarchive-slow",
        turn(dir.path()).resume("thr-old"),
        RunOptions::default()
            .driver(DriverSettings::default().unarchive_timeout(Duration::from_millis(300))),
    )
    .await;
    assert_eq!(ran.outcome.resumed, Some(false));
    assert!(
        ran.text().contains("resumes=1 unarchives=1"),
        "{}",
        ran.text()
    );
    assert!(started.elapsed() < Duration::from_secs(5));
}

async fn a_rejected_resume_starts_a_new_thread() {
    let dir = tempfile::tempdir().unwrap();
    let ran = go(
        "unknown",
        turn(dir.path()).resume("thr-old"),
        RunOptions::default(),
    )
    .await;
    assert_eq!(ran.outcome.resumed, Some(false));
    assert!(ran.text().contains("thread=thr-new resumes=1 unarchives=0"));
}

async fn a_server_that_lingers_is_terminated() {
    let dir = tempfile::tempdir().unwrap();
    let started = Instant::now();
    let ran = go(
        "linger",
        turn(dir.path()),
        RunOptions::default()
            .driver(DriverSettings::default().exit_grace(Duration::from_millis(200))),
    )
    .await;
    assert!(ran.outcome.completed && !ran.outcome.failed);
    assert_eq!(ran.outcome.exit.signal, Some(15));
    assert!(started.elapsed() < Duration::from_secs(10));
}

// ---------------------------------------------------------------- runner

type Test = fn() -> std::pin::Pin<Box<dyn std::future::Future<Output = ()>>>;

macro_rules! tests {
    ($($name:ident),* $(,)?) => {
        &[$((stringify!($name), (|| Box::pin($name())) as Test)),*]
    };
}

fn main() {
    if let Ok(scenario) = std::env::var("FAKE_CODEX_SCENARIO") {
        let server = Server {
            lines: std::io::stdin().lock().lines(),
            next_id: 0,
        };
        server.run(&scenario);
        return;
    }
    let all: &[(&str, Test)] = tests![
        a_supervised_turn_routes_its_approval_to_us,
        a_denial_is_declined_and_the_row_closes_with_it,
        supervised_without_an_approver_declines,
        unattended_threads_never_ask,
        an_old_server_gets_no_patch_previews,
        cancelling_interrupts_the_turn,
        a_stored_thread_is_resumed,
        an_archived_thread_is_unarchived_once_then_resumed,
        a_thread_still_archived_after_unarchiving_is_given_up,
        a_slow_unarchive_times_out_and_is_given_up,
        a_rejected_resume_starts_a_new_thread,
        a_server_that_lingers_is_terminated,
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
