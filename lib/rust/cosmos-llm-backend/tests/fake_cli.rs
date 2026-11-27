//! Detection, probing and launching against fake CLIs: small shell scripts
//! written to a temporary directory, so no real agent needs to be installed.

#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use cosmos_llm_backend::{
    plan, spawn, AuthStatus, BackendSpec, DetectOptions, Detected, Detector, DiagnosticCode,
    LaunchError, ModelsSource, PlanOptions, Posture, PromptMethod, Turn,
};
use serde_json::{json, Value};

fn write_script(dir: &Path, name: &str, body: &str) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

fn spec(v: Value) -> BackendSpec {
    let s: BackendSpec = serde_json::from_value(v).unwrap();
    s.validate().unwrap();
    s
}

fn options(dir: &Path) -> DetectOptions {
    DetectOptions::default()
        .search_path(dir.as_os_str())
        .probe_timeout(Duration::from_secs(5))
}

/// A CLI with `--version`, `auth status`, `--help`, a hidden `--secret`
/// flag, and `models`.
const FAKE: &str = r#"
case "$1" in
  --version) echo "fake-agent 1.2.3"; echo "build abc" ;;
  auth) echo "Logged in as someone"; exit 0 ;;
  --help) echo "Usage: fake [options]"; echo "  --add-dir <dir>   more dirs"; echo "  --model <m>" ;;
  --secret) echo "error: option '--secret <mode>' argument '$2' is invalid" >&2; exit 1 ;;
  --nope) echo "error: unknown option '--nope'" >&2; exit 1 ;;
  models) printf 'prov/alpha  (default)\nprov/beta\n' ;;
  *) echo "unexpected: $*" >&2; exit 64 ;;
esac
"#;

fn fake_spec(id: &str) -> BackendSpec {
    spec(json!({
        "id": id,
        "bins": ["fake-agent"],
        "auth_probe": {"args": ["auth", "status"], "missing_patterns": ["not logged in"]},
        "models": {"type": "command", "args": ["models"], "format": "lines", "fallback": [{"id": "x"}]},
        "capabilities_probe": [
            {"capability": "add_dir", "flag": "--add-dir", "method": "help"},
            {"capability": "resume", "flag": "--resume", "method": "help"},
            {"capability": "secret", "flag": "--secret", "method": "reject_check"},
            {"capability": "nope", "flag": "--nope", "method": "reject_check"}
        ],
        "args": [{"args": ["--json"]}, {"args": ["--resume", "{resume_id}"], "when": [{"type": "capability", "name": "resume"}]}],
        "stream_format": "plain",
        "approvals": "denies"
    }))
}

#[tokio::test]
async fn probes_version_auth_capabilities_and_models() {
    let dir = tempfile::tempdir().unwrap();
    let bin = write_script(dir.path(), "fake-agent", FAKE);

    let detector = Detector::new(options(dir.path()));
    let d = detector.detect_one(&fake_spec("fake")).await;

    assert!(d.available, "{d:?}");
    assert_eq!(d.path.as_deref(), Some(bin.as_path()));
    assert_eq!(d.version.as_deref(), Some("fake-agent 1.2.3"));
    assert_eq!(d.auth, AuthStatus::Ok);
    // `--help` lists `--add-dir` but not `--resume`.
    assert!(d.has("add_dir"));
    assert!(!d.has("resume"));
    assert_eq!(d.capabilities.get("resume"), Some(&false));
    // The hidden flag rejects the value, not the option.
    assert!(d.has("secret"));
    assert!(!d.has("nope"));
    assert_eq!(d.models_source, ModelsSource::Live);
    let ids: Vec<_> = d.models.iter().map(|m| m.id.as_str()).collect();
    assert_eq!(ids, ["prov/alpha", "prov/beta"]);
    assert!(d.diagnostics.is_empty(), "{:?}", d.diagnostics);
}

#[tokio::test]
async fn a_capability_that_is_off_keeps_its_flag_out() {
    let dir = tempfile::tempdir().unwrap();
    write_script(dir.path(), "fake-agent", FAKE);
    let s = fake_spec("fake");
    let d = Detector::new(options(dir.path())).detect_one(&s).await;
    let turn = Turn::new("hi", dir.path())
        .uses_tools(false)
        .resume("sess-1");
    let inv = plan(&s, &d, &turn, &PlanOptions::default()).unwrap();
    assert_eq!(inv.args, ["--json"]);
}

#[tokio::test]
async fn one_hanging_backend_does_not_hold_up_the_others() {
    let dir = tempfile::tempdir().unwrap();
    write_script(dir.path(), "fake-agent", FAKE);
    write_script(dir.path(), "hangs", "exec sleep 30");
    let hanging = spec(json!({
        "id": "hangs", "bins": ["hangs"], "args": [], "stream_format": "plain"
    }));
    let missing = spec(json!({
        "id": "missing", "bins": ["not-installed-anywhere"], "args": [], "stream_format": "plain"
    }));

    let detector = Detector::new(options(dir.path()).probe_timeout(Duration::from_millis(300)));
    let started = Instant::now();
    let found = detector
        .detect(&[hanging, fake_spec("fake"), missing])
        .await;
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "{:?}",
        started.elapsed()
    );

    let ids: Vec<_> = found.iter().map(|d| d.id.as_str()).collect();
    assert_eq!(ids, ["hangs", "fake", "missing"]);
    assert!(!found[0].available);
    assert_eq!(found[0].diagnostics[0].code, DiagnosticCode::ProbeTimedOut);
    assert!(found[1].available);
    assert!(!found[2].available);
    assert_eq!(found[2].diagnostics[0].code, DiagnosticCode::NotFound);
}

#[tokio::test]
async fn a_hanging_capability_probe_leaves_only_that_capability_off() {
    let dir = tempfile::tempdir().unwrap();
    write_script(
        dir.path(),
        "fake-agent",
        r#"case "$1" in --version) echo 1.0 ;; --slow) exec sleep 30 ;; *) exit 1 ;; esac"#,
    );
    let s = spec(json!({
        "id": "slowcap", "bins": ["fake-agent"], "args": [], "stream_format": "plain",
        "capabilities_probe": [{"capability": "slow", "flag": "--slow", "method": "reject_check"}]
    }));
    let d = Detector::new(options(dir.path()).probe_timeout(Duration::from_millis(300)))
        .detect_one(&s)
        .await;
    assert!(d.available);
    assert!(!d.has("slow"));
    assert_eq!(d.diagnostics[0].code, DiagnosticCode::ProbeTimedOut);
}

#[tokio::test]
async fn failures_are_reported_not_raised() {
    let dir = tempfile::tempdir().unwrap();
    write_script(
        dir.path(),
        "fake-agent",
        r#"case "$1" in --version) echo 2.0 ;; auth) echo "Not logged in" ;; models) exit 3 ;; esac"#,
    );
    let d = Detector::new(options(dir.path()))
        .detect_one(&fake_spec("fake"))
        .await;
    assert!(d.available);
    assert_eq!(d.auth, AuthStatus::Missing);
    assert_eq!(d.models_source, ModelsSource::Fallback);
    assert_eq!(d.models[0].id, "x");
    let codes: Vec<_> = d.diagnostics.iter().map(|x| x.code).collect();
    assert!(codes.contains(&DiagnosticCode::AuthMissing), "{codes:?}");
    assert!(codes.contains(&DiagnosticCode::ModelsFallback), "{codes:?}");
}

#[tokio::test]
async fn a_failing_version_probe_makes_the_backend_unavailable() {
    let dir = tempfile::tempdir().unwrap();
    write_script(dir.path(), "fake-agent", "echo broken >&2; exit 2");
    let d = Detector::new(options(dir.path()))
        .detect_one(&fake_spec("fake"))
        .await;
    assert!(!d.available);
    assert_eq!(d.diagnostics[0].code, DiagnosticCode::ProbeFailed);
    assert!(d.diagnostics[0].message.contains("broken"));
}

#[tokio::test]
async fn results_are_cached_until_the_executable_changes() {
    let dir = tempfile::tempdir().unwrap();
    let counter = dir.path().join("count");
    let body = format!(
        r#"echo x >> "{}"; case "$1" in --version) echo 1.0 ;; esac"#,
        counter.display()
    );
    let bin = write_script(dir.path(), "fake-agent", &body);
    let s = spec(json!({"id": "c", "bins": ["fake-agent"], "args": [], "stream_format": "plain"}));
    let detector = Detector::new(options(dir.path()));

    let runs = || std::fs::read_to_string(&counter).unwrap().lines().count();
    detector.detect_one(&s).await;
    detector.detect_one(&s).await;
    assert_eq!(runs(), 1);

    // Reinstalling changes the size, which invalidates the entry.
    std::fs::write(&bin, format!("#!/bin/sh\n{body}\n# v2\n")).unwrap();
    detector.detect_one(&s).await;
    assert_eq!(runs(), 2);

    detector.clear();
    detector.detect_one(&s).await;
    assert_eq!(runs(), 3);
}

/// Prints its argument count, then echoes stdin.
const ECHO: &str = r#"echo "argc=$#"; cat"#;

fn echo_spec(methods: Value) -> BackendSpec {
    spec(json!({
        "id": "echo",
        "bins": ["echo-agent"],
        "args": [{"args": ["--print"]}, {"args": ["{prompt}"]}, {"args": ["--file", "{prompt_file}"]}],
        "prompt_delivery": {"methods": methods},
        "stream_format": "plain",
        "approvals": "denies"
    }))
}

#[tokio::test]
async fn a_large_prompt_goes_by_stdin_even_when_arguments_are_preferred() {
    let dir = tempfile::tempdir().unwrap();
    write_script(dir.path(), "echo-agent", ECHO);
    let s = echo_spec(json!(["arg", "stdin"]));
    let d = Detector::new(options(dir.path())).detect_one(&s).await;
    assert!(d.available);

    let small = Turn::new("short prompt", dir.path()).uses_tools(false);
    let inv = plan(&s, &d, &small, &PlanOptions::default()).unwrap();
    assert_eq!(inv.prompt_method, PromptMethod::Arg);
    assert_eq!(inv.args, ["--print", "short prompt"]);
    assert_eq!(inv.stdin, None);

    let prompt: String = "0123456789abcdef\n".repeat(200 * 1024 / 17 + 1);
    assert!(prompt.len() > 200 * 1024);
    let big = Turn::new(prompt.clone(), dir.path()).uses_tools(false);
    let inv = plan(&s, &d, &big, &PlanOptions::default()).unwrap();
    assert_eq!(inv.prompt_method, PromptMethod::Stdin);
    assert_eq!(inv.args, ["--print"]);

    let mut proc = spawn(&inv).await.unwrap();
    let out = String::from_utf8(proc.read_to_end().await.unwrap()).unwrap();
    let exit = proc.wait().await.unwrap();
    assert!(exit.success(), "{exit:?}");
    assert_eq!(out, format!("argc=1\n{prompt}"));
}

#[tokio::test]
async fn a_prompt_too_large_for_every_method_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    write_script(dir.path(), "echo-agent", ECHO);
    let s = echo_spec(json!(["arg"]));
    let d = Detected::assume("echo", dir.path().join("echo-agent"));
    let big = Turn::new("x".repeat(300 * 1024), dir.path()).uses_tools(false);
    let err = plan(&s, &d, &big, &PlanOptions::default()).unwrap_err();
    assert!(matches!(err, LaunchError::PromptTooLarge { .. }), "{err}");
}

#[tokio::test]
async fn a_prompt_file_is_written_and_removed() {
    let dir = tempfile::tempdir().unwrap();
    write_script(dir.path(), "echo-agent", r#"cat "$3""#);
    let s = echo_spec(json!(["file"]));
    let d = Detected::assume("echo", dir.path().join("echo-agent"));
    let turn = Turn::new("from a file", dir.path()).uses_tools(false);
    let opts = PlanOptions::default().prompt_dir(dir.path());
    let inv = plan(&s, &d, &turn, &opts).unwrap();
    let file = inv.prompt_file.clone().unwrap().path;
    assert_eq!(inv.args[0], "--print");
    assert_eq!(inv.args[1], "--file");

    let mut proc = spawn(&inv).await.unwrap();
    assert!(file.exists());
    let out = proc.read_to_end().await.unwrap();
    proc.wait().await.unwrap();
    assert_eq!(out, b"from a file");
    assert!(!file.exists());

    let err = plan(&s, &d, &turn, &PlanOptions::default()).unwrap_err();
    assert_eq!(err, LaunchError::NoPromptDir("echo".into()));
}

#[tokio::test]
async fn supervised_refuses_a_backend_whose_only_mode_is_yolo() {
    let dir = tempfile::tempdir().unwrap();
    write_script(dir.path(), "yolo-agent", r#"echo "$@""#);
    let s = spec(json!({
        "id": "yolo",
        "bins": ["yolo-agent"],
        "args": [{"args": ["--yolo"], "when": [{"type": "unattended"}]}, {"args": ["{prompt}"]}],
        "prompt_delivery": {"methods": ["arg"]},
        "stream_format": "plain",
        "approvals": "none"
    }));
    assert_eq!(s.headless_args(), ["--yolo"]);
    let d = Detector::new(options(dir.path())).detect_one(&s).await;

    // Refused even for a turn that promises no tools.
    for uses_tools in [true, false] {
        let turn = Turn::new("hi", dir.path()).uses_tools(uses_tools);
        let err = plan(&s, &d, &turn, &PlanOptions::default()).unwrap_err();
        assert!(matches!(err, LaunchError::Refused { .. }), "{err}");
    }

    let turn = Turn::new("hi", dir.path()).posture(Posture::Unattended);
    let inv = plan(&s, &d, &turn, &PlanOptions::default()).unwrap();
    assert_eq!(inv.args, ["--yolo", "hi"]);
    let mut proc = spawn(&inv).await.unwrap();
    assert_eq!(proc.read_to_end().await.unwrap(), b"--yolo hi\n");
    assert!(proc.wait().await.unwrap().success());
}

#[tokio::test]
async fn spawn_reports_exit_code_and_stderr() {
    let dir = tempfile::tempdir().unwrap();
    write_script(dir.path(), "echo-agent", "echo oops >&2; exit 7");
    let s = echo_spec(json!(["stdin"]));
    let d = Detected::assume("echo", dir.path().join("echo-agent"));
    let inv = plan(
        &s,
        &d,
        &Turn::new("x", dir.path()).uses_tools(false),
        &PlanOptions::default(),
    )
    .unwrap();
    let mut proc = spawn(&inv).await.unwrap();
    proc.read_to_end().await.unwrap();
    let exit = proc.wait().await.unwrap();
    assert_eq!(exit.code, Some(7));
    assert_eq!(exit.stderr_tail, "oops\n");
}
