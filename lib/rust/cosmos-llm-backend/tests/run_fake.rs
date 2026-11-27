//! `run` end to end against fake CLIs that replay recorded streams.

#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::Duration;

use cosmos_llm::CancellationToken;
use cosmos_llm_backend::{run, Detected, Posture, Registry, RunOptions, Turn};
use cosmos_llm_tool::{AgentEvent, TurnStop};
use tokio::sync::mpsc;

fn fixture(rel: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(rel)
}

fn write_script(dir: &Path, name: &str, body: &str) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

async fn collect(mut rx: mpsc::Receiver<AgentEvent>) -> Vec<AgentEvent> {
    let mut out = Vec::new();
    while let Some(e) = rx.recv().await {
        out.push(e);
    }
    out
}

fn unattended(dir: &Path) -> Turn {
    Turn::new("do it", dir).posture(Posture::Unattended)
}

#[tokio::test]
async fn a_replayed_claude_stream_becomes_agent_events() {
    let dir = tempfile::tempdir().unwrap();
    // Reads the prompt from stdin, then replays a recording.
    let body = format!(
        "cat > {}/prompt.txt\ncat {}",
        dir.path().display(),
        fixture("claude/partial-tool-subagent.jsonl").display()
    );
    let bin = write_script(dir.path(), "claude", &body);
    let reg = Registry::builtin();
    let (tx, rx) = mpsc::channel(8);
    let collector = tokio::spawn(collect(rx));

    let outcome = run(
        reg.get("claude").unwrap(),
        &Detected::assume("claude", bin),
        &unattended(dir.path()),
        RunOptions::default(),
        tx,
    )
    .await
    .unwrap();
    let events = collector.await.unwrap();

    assert!(outcome.exit.success());
    assert!(outcome.completed && !outcome.failed && !outcome.interrupted);
    assert_eq!(outcome.session_id.as_deref(), Some("sess-1"));
    assert_eq!(
        std::fs::read_to_string(dir.path().join("prompt.txt")).unwrap(),
        "do it"
    );
    let expected: Vec<AgentEvent> = serde_json::from_str(
        &std::fs::read_to_string(fixture("claude/partial-tool-subagent.events.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(events, expected);
}

#[tokio::test]
async fn a_crash_without_a_result_is_an_error_with_stderr() {
    let dir = tempfile::tempdir().unwrap();
    let bin = write_script(
        dir.path(),
        "codex",
        r#"echo '{"type":"thread.started","thread_id":"t1"}'
echo '{"type":"turn.started"}'
echo 'panicked at codex-core' >&2
exit 3"#,
    );
    let reg = Registry::builtin();
    let (tx, rx) = mpsc::channel(8);
    let collector = tokio::spawn(collect(rx));
    let outcome = run(
        reg.get("codex").unwrap(),
        &Detected::assume("codex", bin),
        &unattended(dir.path()),
        RunOptions::default(),
        tx,
    )
    .await
    .unwrap();
    let events = collector.await.unwrap();
    assert_eq!(outcome.exit.code, Some(3));
    assert!(outcome.failed && !outcome.completed);
    assert_eq!(outcome.session_id.as_deref(), Some("t1"));
    match events.last().unwrap() {
        AgentEvent::Error { message, .. } => {
            assert_eq!(message, "codex exited with code 3: panicked at codex-core");
        }
        other => panic!("{other:?}"),
    }
}

#[tokio::test]
async fn a_clean_exit_without_a_result_is_still_an_error() {
    let dir = tempfile::tempdir().unwrap();
    let bin = write_script(
        dir.path(),
        "gemini",
        r#"echo '{"type":"message","role":"assistant","content":"half"}'"#,
    );
    let reg = Registry::builtin();
    let (tx, rx) = mpsc::channel(8);
    let collector = tokio::spawn(collect(rx));
    let outcome = run(
        reg.get("gemini").unwrap(),
        &Detected::assume("gemini", bin),
        &unattended(dir.path()),
        RunOptions::default(),
        tx,
    )
    .await
    .unwrap();
    let events = collector.await.unwrap();
    assert!(outcome.failed);
    assert!(matches!(
        events.last(),
        Some(AgentEvent::Error { message, .. }) if message.contains("before finishing")
    ));
}

#[tokio::test]
async fn cancelling_kills_the_process_and_ends_the_turn_interrupted() {
    let dir = tempfile::tempdir().unwrap();
    let bin = write_script(
        dir.path(),
        "opencode",
        r#"echo '{"type":"step_start","sessionID":"ses_1","part":{}}'
echo '{"type":"text","sessionID":"ses_1","part":{"text":"working"}}'
exec sleep 30"#,
    );
    let reg = Registry::builtin();
    let (tx, mut rx) = mpsc::channel(8);
    let token = CancellationToken::new();
    let canceller = token.clone();
    let collector = tokio::spawn(async move {
        let mut out = Vec::new();
        while let Some(e) = rx.recv().await {
            if matches!(e, AgentEvent::TextDelta { .. }) {
                canceller.cancel();
            }
            out.push(e);
        }
        out
    });
    let outcome = tokio::time::timeout(
        Duration::from_secs(10),
        run(
            reg.get("opencode").unwrap(),
            &Detected::assume("opencode", bin),
            &unattended(dir.path()),
            RunOptions::default().cancel(token),
            tx,
        ),
    )
    .await
    .expect("cancel stops the run")
    .unwrap();
    let events = collector.await.unwrap();
    assert!(outcome.interrupted);
    assert_eq!(
        events.last(),
        Some(&AgentEvent::TurnFinished {
            turn: 1,
            stop: TurnStop::Interrupted
        })
    );
}

#[tokio::test]
async fn raw_frames_only_when_asked() {
    let dir = tempfile::tempdir().unwrap();
    let bin = write_script(
        dir.path(),
        "gemini",
        r#"echo '{"type":"something_new","x":1}'
echo '{"type":"result","status":"success"}'"#,
    );
    let reg = Registry::builtin();
    for emit_raw in [false, true] {
        let (tx, rx) = mpsc::channel(8);
        let collector = tokio::spawn(collect(rx));
        run(
            reg.get("gemini").unwrap(),
            &Detected::assume("gemini", &bin),
            &unattended(dir.path()),
            RunOptions::default().emit_raw(emit_raw),
            tx,
        )
        .await
        .unwrap();
        let events = collector.await.unwrap();
        let raws = events
            .iter()
            .filter(|e| matches!(e, AgentEvent::Raw { .. }))
            .count();
        assert_eq!(raws, usize::from(emit_raw));
    }
}

#[tokio::test]
async fn plain_text_keeps_its_formatting() {
    let dir = tempfile::tempdir().unwrap();
    let bin = write_script(dir.path(), "plain", r#"printf '  indented\n\nlast'"#);
    let spec = serde_json::from_value(serde_json::json!({
        "id": "plain", "bins": ["plain"], "args": [], "stream_format": "plain",
        "approvals": "denies"
    }))
    .unwrap();
    let (tx, rx) = mpsc::channel(8);
    let collector = tokio::spawn(collect(rx));
    let turn = Turn::new("x", dir.path()).uses_tools(false);
    let outcome = run(
        &spec,
        &Detected::assume("plain", bin),
        &turn,
        RunOptions::default(),
        tx,
    )
    .await
    .unwrap();
    let events = collector.await.unwrap();
    assert!(outcome.completed && !outcome.failed);
    let text: String = events
        .iter()
        .filter_map(|e| match e {
            AgentEvent::TextDelta { text } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(text, "  indented\n\nlast");
    assert_eq!(
        events.last(),
        Some(&AgentEvent::TurnFinished {
            turn: 1,
            stop: TurnStop::EndTurn
        })
    );
}
