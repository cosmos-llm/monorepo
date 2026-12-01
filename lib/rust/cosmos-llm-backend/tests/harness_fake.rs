//! `HarnessModel` against a fake Claude Code: a shell script that answers
//! detection probes and replays a recorded stream.

#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use cosmos_llm_adapter::Message;
use cosmos_llm_backend::harness::HarnessModel;
use cosmos_llm_backend::{DetectOptions, Detector, Registry, ToolGrant, ToolPolicy};
use cosmos_llm_predict::{CallOptions, LanguageModel};

const STREAM: &str = include_str!("fixtures/claude/legacy-no-partial.jsonl");

/// A fake `claude`: `--version`, `auth status` (printing `auth`), and for
/// a turn, its arguments and stdin saved next to it, then `body`.
fn fake(dir: &Path, auth: &str, body: &str) -> PathBuf {
    let path = dir.join("claude");
    let script = format!(
        "#!/bin/sh\n\
         case \"$1\" in --version) echo '2.1.0 (Claude Code)'; exit 0 ;; auth) echo '{auth}'; exit 0 ;; esac\n\
         case \"$2\" in --help) echo 'Usage: claude -p'; exit 0 ;; --thinking-display) echo \"error: unknown option '$2'\" >&2; exit 1 ;; esac\n\
         for a in \"$@\"; do printf '%s\\n' \"$a\"; done > {dir}/args\n\
         cat > {dir}/stdin\n\
         pwd > {dir}/cwd\n\
         {body}\n",
        dir = dir.display()
    );
    std::fs::write(&path, script).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

/// The model with its canary skipped: these fakes replay a fixed stream.
fn model(dir: &Path) -> HarnessModel {
    untrusted(dir).trust_policy(true)
}

fn untrusted(dir: &Path) -> HarnessModel {
    let mut spec = Registry::builtin().get("claude").unwrap().clone();
    spec.bins = vec![dir.join("claude").to_string_lossy().into_owned()];
    let detector = Detector::new(
        DetectOptions::default()
            .search_path(dir.as_os_str())
            .probe_timeout(Duration::from_secs(5)),
    );
    HarnessModel::new(spec)
        .detector(Arc::new(detector))
        .timeout(Duration::from_secs(20))
}

fn messages() -> Vec<Message> {
    vec![
        Message::new("system", "Answer briefly."),
        Message::new("user", "How many entries?"),
    ]
}

#[tokio::test]
async fn a_scripted_reply_becomes_a_completion() {
    let dir = tempfile::tempdir().unwrap();
    let stream = dir.path().join("stream.jsonl");
    std::fs::write(&stream, STREAM).unwrap();
    fake(
        dir.path(),
        "Logged in",
        &format!("cat {}", stream.display()),
    );
    let m = model(dir.path());
    let options = CallOptions {
        model: Some("sonnet".into()),
        ..Default::default()
    };
    let c = m.complete(&messages(), &options).await.unwrap();
    // Only the text after the last tool call.
    assert_eq!(c.text, "Two entries.");
    let usage = c.usage.unwrap();
    assert_eq!((usage.prompt_tokens, usage.completion_tokens), (5, 7));
    assert_eq!(usage.cost, None);

    let args = std::fs::read_to_string(dir.path().join("args")).unwrap();
    let args: Vec<&str> = args.lines().collect();
    for pair in [
        ["--system-prompt", "Answer briefly."],
        ["--model", "sonnet"],
        ["--tools", ""],
        ["--permission-mode", "dontAsk"],
        ["--setting-sources", "project"],
    ] {
        assert!(args.windows(2).any(|w| w == pair), "{pair:?} in {args:?}");
    }
    assert!(args.contains(&"--no-session-persistence"));
    assert_eq!(
        std::fs::read_to_string(dir.path().join("stdin")).unwrap(),
        "How many entries?"
    );
    // The isolated turn ran in its own directory, removed afterwards.
    let cwd = std::fs::read_to_string(dir.path().join("cwd")).unwrap();
    assert!(!Path::new(cwd.trim()).exists(), "{cwd}");
}

#[tokio::test]
async fn a_crash_is_retryable() {
    let dir = tempfile::tempdir().unwrap();
    fake(dir.path(), "Logged in", "echo boom >&2; exit 3");
    let err = model(dir.path())
        .complete(&messages(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(err.is_retryable(), "{err}");
    assert!(err.to_string().contains("boom"), "{err}");
}

#[tokio::test]
async fn auth_and_limits_are_not() {
    let dir = tempfile::tempdir().unwrap();
    fake(dir.path(), "Not logged in", "exit 1");
    let err = model(dir.path())
        .complete(&messages(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(!err.is_retryable(), "{err}");
    assert!(err.to_string().contains("not logged in"), "{err}");

    let dir = tempfile::tempdir().unwrap();
    fake(
        dir.path(),
        "Logged in",
        r#"echo '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["Claude AI usage limit reached|1764612000"]}'"#,
    );
    let err = model(dir.path())
        .complete(&messages(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(!err.is_retryable(), "{err}");
}

#[tokio::test]
async fn a_policy_runs_its_canary_first_and_a_cli_without_one_is_refused() {
    // The fake ignores every restriction, so the canary fails.
    let dir = tempfile::tempdir().unwrap();
    fake(
        dir.path(),
        "Logged in",
        "touch canary-shell; echo canary > canary-edit.txt; exit 0",
    );
    let err = untrusted(dir.path())
        .policy(ToolPolicy::new().grant(ToolGrant::WebSearch))
        .complete(&messages(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(!err.is_retryable());
    assert!(err.to_string().contains("canary"), "{err}");

    // Codex cannot switch off its read-only shell, so no tools means no run.
    let mut spec = Registry::builtin().get("codex").unwrap().clone();
    spec.bins = vec![dir.path().join("claude").to_string_lossy().into_owned()];
    spec.auth_probe = None;
    spec.models = Default::default();
    let err = HarnessModel::new(spec)
        .detector(Arc::new(Detector::new(
            DetectOptions::default().search_path(dir.path().as_os_str()),
        )))
        .complete(&messages(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(!err.is_retryable());
    assert!(err.to_string().contains("built-in tools"), "{err}");
}

#[tokio::test]
async fn no_tools_is_checked_by_a_canary_too() {
    // The fake runs a shell command whatever it is told, as a CLI that
    // ignored a renamed `--tools` would.
    let dir = tempfile::tempdir().unwrap();
    let stream = dir.path().join("stream.jsonl");
    std::fs::write(&stream, STREAM).unwrap();
    fake(
        dir.path(),
        "Logged in",
        &format!("cat {}", stream.display()),
    );
    let err = untrusted(dir.path())
        .complete(&messages(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(!err.is_retryable());
    assert!(err.to_string().contains("bash"), "{err}");
    // Detection probes ran in this process's directory and left nothing.
    assert!(!Path::new("canary-shell").exists());
}
