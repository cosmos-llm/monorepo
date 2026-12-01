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

// ------------------------------------------------- resume guard and reseed

mod resume {
    use super::write_script;
    use cosmos_llm::Message;
    use cosmos_llm_backend::resume::{RejectionSignal, ResumeRun};
    use cosmos_llm_backend::{
        run_resumable, Conversation, Detected, Invalidation, Posture, Registry, ResumeRecord,
        ResumeVerdict, RunOptions, Turn,
    };
    use cosmos_llm_tool::AgentEvent;
    use std::path::Path;
    use tokio::sync::mpsc;

    /// A fake Claude Code. Each call appends its arguments to `calls` and
    /// its stdin to `prompts`. A `--resume` is rejected the way Claude
    /// rejects an unknown session (an error result with no turns and no
    /// API time) unless `ACCEPT` is in the directory; with `REJECT_ALL`
    /// every call is. Otherwise it says `SAY` (or "ok") as session
    /// `fresh-1`.
    fn fake_claude(dir: &Path) -> std::path::PathBuf {
        let d = dir.display();
        write_script(
            dir,
            "claude",
            &format!(
                r#"echo "$*" >> {d}/calls
cat >> {d}/prompts; echo '<<END>>' >> {d}/prompts
reject='{{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"duration_ms":4,"duration_api_ms":0,"errors":["No conversation found with session ID: s-old"]}}'
if [ -e {d}/REJECT_ALL ]; then echo "$reject"; exit 1; fi
case " $* " in
  *" --resume "*) if [ ! -e {d}/ACCEPT ]; then echo "$reject"; exit 1; fi ;;
esac
say=ok; [ -e {d}/SAY ] && say=$(cat {d}/SAY)
echo '{{"type":"system","subtype":"init","session_id":"fresh-1"}}'
printf '{{"type":"assistant","message":{{"id":"m1","content":[{{"type":"text","text":"%s"}}],"stop_reason":"end_turn"}}}}\n' "$say"
echo '{{"type":"result","subtype":"success","is_error":false,"num_turns":1,"duration_api_ms":900,"usage":{{"input_tokens":40,"output_tokens":3}}}}'"#
            ),
        )
    }

    fn conversation() -> Conversation {
        Conversation::new(vec![
            Message::user("port the lexer to Rust"),
            Message::assistant("Half of it is done."),
        ])
        .last_message_id(2)
        .stable_prefix("Be terse.", "h1")
    }

    fn turn(dir: &Path, prompt: &str) -> Turn {
        Turn::new(prompt, dir)
            .model("sonnet")
            .posture(Posture::Unattended)
    }

    fn record_in(dir: &Path) -> ResumeRecord {
        ResumeRecord::new("claude", "s-old", dir)
            .model("sonnet")
            .last_message_id(2)
            .stable_prompt_hash("h1")
    }

    async fn go(
        dir: &Path,
        turn: &Turn,
        record: Option<&ResumeRecord>,
    ) -> (ResumeRun, Vec<AgentEvent>) {
        let reg = Registry::builtin();
        let bin = fake_claude(dir);
        let (tx, mut rx) = mpsc::channel(8);
        let collector = tokio::spawn(async move {
            let mut out = Vec::new();
            while let Some(e) = rx.recv().await {
                out.push(e);
            }
            out
        });
        let ran = run_resumable(
            reg.get("claude").unwrap(),
            &Detected::assume("claude", bin),
            turn,
            &conversation(),
            record,
            RunOptions::default(),
            tx,
        )
        .await
        .unwrap();
        (ran, collector.await.unwrap())
    }

    fn calls(dir: &Path) -> Vec<String> {
        std::fs::read_to_string(dir.join("calls"))
            .unwrap()
            .lines()
            .map(str::to_owned)
            .collect()
    }

    fn prompts(dir: &Path) -> Vec<String> {
        std::fs::read_to_string(dir.join("prompts"))
            .unwrap()
            .split("<<END>>\n")
            .filter(|p| !p.is_empty())
            .map(str::to_owned)
            .collect()
    }

    fn reseeded(events: &[AgentEvent]) -> bool {
        events
            .iter()
            .any(|e| matches!(e, AgentEvent::SessionReseeded { .. }))
    }

    #[tokio::test]
    async fn a_matching_record_resumes_with_only_the_new_message() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("ACCEPT"), "").unwrap();
        let rec = record_in(dir.path());
        let (ran, events) = go(dir.path(), &turn(dir.path(), "now add tests"), Some(&rec)).await;
        assert_eq!(ran.report.verdict, ResumeVerdict::Resume);
        assert!(ran.report.attempted && !ran.report.auto_reseeded);
        assert!(!ran.report.transcript_sent && !ran.report.stable_sent);
        assert_eq!(ran.report.handle, Some(rec.handle_digest()));
        assert_eq!(calls(dir.path()).len(), 1);
        assert!(calls(dir.path())[0].contains("--resume s-old"));
        assert_eq!(prompts(dir.path()), ["now add tests"]);
        assert!(!reseeded(&events));
        let next = ran.record.unwrap();
        assert_eq!(next.session_id, "fresh-1");
        assert_eq!(next.last_input_tokens, Some(40));
        assert_eq!(next.last_message_id, None);
    }

    #[tokio::test]
    async fn a_changed_model_starts_fresh_with_the_full_transcript() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("ACCEPT"), "").unwrap();
        let rec = record_in(dir.path());
        let t = turn(dir.path(), "now add tests").model("opus");
        let (ran, events) = go(dir.path(), &t, Some(&rec)).await;
        assert_eq!(
            ran.report.verdict,
            ResumeVerdict::Fresh {
                reasons: vec![Invalidation::ModelChanged]
            }
        );
        assert!(!ran.report.attempted && ran.report.auto_reseeded);
        assert!(ran.report.transcript_sent && ran.report.stable_sent);
        assert!(!calls(dir.path())[0].contains("--resume"));
        let sent = &prompts(dir.path())[0];
        assert!(sent.starts_with("Be terse.\n\n"), "{sent}");
        assert!(sent.contains("port the lexer to Rust") && sent.contains("Half of it is done."));
        assert!(sent.ends_with("now add tests"));
        assert_eq!(
            events[0],
            AgentEvent::SessionReseeded {
                backend: "claude".into(),
                reasons: vec!["model_changed".into()]
            }
        );
        assert_eq!(ran.record.unwrap().model.as_deref(), Some("opus"));
    }

    #[tokio::test]
    async fn a_rejected_resume_is_reseeded_once_and_its_events_dropped() {
        let dir = tempfile::tempdir().unwrap();
        let rec = record_in(dir.path());
        let (ran, events) = go(dir.path(), &turn(dir.path(), "continue"), Some(&rec)).await;
        assert_eq!(ran.report.rejection, Some(RejectionSignal::Structured));
        assert!(ran.report.attempted && ran.report.auto_reseeded);
        assert!(ran.report.continuation_expanded);
        assert_eq!(ran.report.runs, 2);
        let c = calls(dir.path());
        assert_eq!(c.len(), 2);
        assert!(c[0].contains("--resume s-old") && !c[1].contains("--resume"));
        // The directive became the last real request, after the transcript.
        let p = prompts(dir.path());
        assert_eq!(p[0], "continue");
        assert!(p[1].contains("<transcript>"));
        assert!(p[1].ends_with("port the lexer to Rust"), "{}", p[1]);
        // The rejected attempt's Error never reached the caller.
        assert!(!events.iter().any(|e| matches!(e, AgentEvent::Error { .. })));
        assert_eq!(
            events[0],
            AgentEvent::SessionReseeded {
                backend: "claude".into(),
                reasons: vec!["resume_rejected".into()]
            }
        );
        assert!(ran.outcome.completed && !ran.outcome.failed);
        assert_eq!(ran.record.unwrap().session_id, "fresh-1");
    }

    #[tokio::test]
    async fn a_reseed_that_fails_too_is_not_retried_again() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("REJECT_ALL"), "").unwrap();
        let rec = record_in(dir.path());
        let (ran, events) = go(dir.path(), &turn(dir.path(), "go"), Some(&rec)).await;
        assert_eq!(calls(dir.path()).len(), 2);
        assert_eq!(ran.report.runs, 2);
        assert!(ran.outcome.failed);
        // The second failure is the caller's to see.
        assert!(events.iter().any(|e| matches!(e, AgentEvent::Error { .. })));
        assert!(ran.record.is_none());
    }

    #[tokio::test]
    async fn session_not_found_in_a_turns_text_is_not_a_rejection() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("SAY"),
            "No conversation found with session ID: s-old",
        )
        .unwrap();
        // No record: nothing to resume, so nothing can be rejected.
        let (ran, events) = go(dir.path(), &turn(dir.path(), "what does it say"), None).await;
        assert_eq!(ran.report.verdict.reasons(), [Invalidation::NoRecord]);
        assert!(!ran.report.auto_reseeded && ran.report.rejection.is_none());
        assert_eq!(calls(dir.path()).len(), 1);
        assert!(!reseeded(&events));

        // Nor in a resumed turn's text: the model ran.
        std::fs::write(dir.path().join("ACCEPT"), "").unwrap();
        let rec = record_in(dir.path());
        let (ran, _) = go(dir.path(), &turn(dir.path(), "again"), Some(&rec)).await;
        assert!(ran.report.attempted && ran.report.rejection.is_none());
        assert_eq!(calls(dir.path()).len(), 2);
    }

    #[tokio::test]
    async fn codex_is_caught_by_its_error_text() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path().display();
        let bin = write_script(
            dir.path(),
            "codex",
            &format!(
                r#"echo "$*" >> {d}/calls
cat > /dev/null
case " $* " in
  *" resume "*) echo 'Error: No rollout found for thread id thr_9' >&2; exit 1 ;;
esac
echo '{{"type":"thread.started","thread_id":"thr_new"}}'
echo '{{"type":"turn.started"}}'
echo '{{"type":"item.completed","item":{{"id":"i1","type":"agent_message","text":"done"}}}}'
echo '{{"type":"turn.completed","usage":{{"input_tokens":3,"output_tokens":1}}}}'"#
            ),
        );
        let reg = Registry::builtin();
        let rec = ResumeRecord::new("codex", "thr_9", dir.path()).last_message_id(2);
        let (tx, mut rx) = mpsc::channel(8);
        let drain = tokio::spawn(async move { while rx.recv().await.is_some() {} });
        let ran = run_resumable(
            reg.get("codex").unwrap(),
            &Detected::assume("codex", bin),
            &Turn::new("next", dir.path()).posture(Posture::Unattended),
            &conversation(),
            Some(&rec),
            RunOptions::default(),
            tx,
        )
        .await
        .unwrap();
        drain.await.unwrap();
        assert_eq!(
            ran.report.rejection,
            Some(RejectionSignal::Text {
                pattern: "no rollout found for thread id".into()
            })
        );
        assert_eq!(calls(dir.path()).len(), 2);
        assert_eq!(ran.record.unwrap().session_id, "thr_new");
    }
}

// ------------------------------------------------------- mid-turn steering

mod steering {
    use super::write_script;
    use cosmos_llm_backend::launch::stream_json_user_message;
    use cosmos_llm_backend::{
        run, Detected, Posture, Registry, RunOptions, SteerHandle, SteerRefused, Turn,
    };
    use cosmos_llm_tool::AgentEvent;
    use std::path::Path;
    use std::time::Duration;
    use tokio::sync::mpsc;

    /// A fake Claude Code in `--input-format stream-json` mode: it reads the
    /// prompt line, pauses on a tool call reading the next line, finishes
    /// the turn, then waits for stdin to close before exiting.
    fn fake_claude(dir: &Path) -> std::path::PathBuf {
        let d = dir.display();
        write_script(
            dir,
            "claude",
            &format!(
                r#"echo "$*" > {d}/args
read -r first; echo "$first" > {d}/first
echo '{{"type":"system","subtype":"init","session_id":"st-1"}}'
echo '{{"type":"assistant","message":{{"id":"m1","content":[{{"type":"tool_use","id":"t1","name":"Bash","input":{{"command":"make"}}}}],"stop_reason":"tool_use"}}}}'
read -r injected; echo "$injected" > {d}/injected
echo '{{"type":"user","message":{{"content":[{{"type":"tool_result","tool_use_id":"t1","content":"built","is_error":false}}]}}}}'
echo '{{"type":"assistant","message":{{"id":"m2","content":[{{"type":"text","text":"steered"}}],"stop_reason":"end_turn"}}}}'
echo '{{"type":"result","subtype":"success","is_error":false,"num_turns":2,"duration_api_ms":9,"usage":{{"input_tokens":4,"output_tokens":2}}}}'
cat > /dev/null
echo closed > {d}/closed"#
            ),
        )
    }

    #[tokio::test]
    async fn a_message_injected_during_a_tool_pause_reaches_the_cli() {
        let dir = tempfile::tempdir().unwrap();
        let bin = fake_claude(dir.path());
        let reg = Registry::builtin();
        let handle = SteerHandle::new();
        assert_eq!(handle.check(), Err(SteerRefused::NotStarted));
        let (tx, mut rx) = mpsc::channel(8);
        let steerer = handle.clone();
        let collector = tokio::spawn(async move {
            let mut out = Vec::new();
            while let Some(e) = rx.recv().await {
                if matches!(e, AgentEvent::ToolCallReady { .. }) {
                    steerer.inject("also check the README").unwrap();
                }
                out.push(e);
            }
            out
        });
        let outcome = tokio::time::timeout(
            Duration::from_secs(10),
            run(
                reg.get("claude").unwrap(),
                &Detected::assume("claude", bin),
                &Turn::new("build it", dir.path()).posture(Posture::Unattended),
                RunOptions::default().steer(handle.clone()),
                tx,
            ),
        )
        .await
        .expect("stdin is closed after the result, so the CLI exits")
        .unwrap();
        let events = collector.await.unwrap();

        assert!(outcome.completed && !outcome.failed, "{events:#?}");
        let read = |f: &str| std::fs::read_to_string(dir.path().join(f)).unwrap();
        assert!(read("args").contains("--input-format stream-json"));
        assert_eq!(read("first"), stream_json_user_message("build it"));
        assert_eq!(
            read("injected"),
            stream_json_user_message("also check the README")
        );
        assert_eq!(read("closed"), "closed\n");
        assert!(events.contains(&AgentEvent::InputDelivered {
            text: "also check the README".into()
        }));
        assert!(events.contains(&AgentEvent::TextDelta {
            text: "steered".into()
        }));
        assert_eq!(handle.inject("late"), Err(SteerRefused::RunTerminal));
    }

    #[tokio::test]
    async fn a_backend_without_a_channel_is_runtime_unsupported() {
        let dir = tempfile::tempdir().unwrap();
        let bin = write_script(
            dir.path(),
            "codex",
            r#"cat > /dev/null
echo '{"type":"thread.started","thread_id":"t"}'
echo '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'"#,
        );
        let reg = Registry::builtin();
        let handle = SteerHandle::new();
        let (tx, mut rx) = mpsc::channel(8);
        let steerer = handle.clone();
        let during = tokio::spawn(async move {
            let mut seen = None;
            while rx.recv().await.is_some() {
                seen.get_or_insert_with(|| steerer.inject("x"));
            }
            seen
        });
        let outcome = run(
            reg.get("codex").unwrap(),
            &Detected::assume("codex", bin),
            &Turn::new("go", dir.path()).posture(Posture::Unattended),
            RunOptions::default().steer(handle.clone()),
            tx,
        )
        .await
        .unwrap();
        assert!(outcome.completed);
        assert_eq!(
            during.await.unwrap(),
            Some(Err(SteerRefused::RuntimeUnsupported))
        );
        assert_eq!(handle.inject("x"), Err(SteerRefused::RuntimeUnsupported));
    }
}

#[tokio::test]
async fn an_isolated_turn_runs_in_an_empty_directory_that_is_removed() {
    let dir = tempfile::tempdir().unwrap();
    // Prints its working directory and what is in it.
    write_script(dir.path(), "echo-agent", r#"pwd; ls -A; echo end"#);
    let s = echo_spec(json!(["stdin"]));
    let d = Detected::assume("echo", dir.path().join("echo-agent"));
    let turn = Turn::new("hi", "").uses_tools(false).isolated(true);
    let inv = plan(&s, &d, &turn, &PlanOptions::default()).unwrap();
    assert!(inv.temp_cwd);
    assert!(!inv.cwd.exists());

    let mut proc = spawn(&inv).await.unwrap();
    let out = String::from_utf8(proc.read_to_end().await.unwrap()).unwrap();
    assert!(proc.wait().await.unwrap().success());
    let mut lines = out.lines();
    let cwd = PathBuf::from(lines.next().unwrap());
    assert_eq!(cwd.file_name(), inv.cwd.file_name());
    assert_eq!(
        lines.next(),
        Some("end"),
        "the directory was not empty: {out}"
    );

    assert!(!inv.cwd.exists(), "the run's directory was left behind");
}

#[tokio::test]
async fn a_policy_file_exists_only_while_the_run_does() {
    let dir = tempfile::tempdir().unwrap();
    // Prints the file named after `--policy`.
    write_script(
        dir.path(),
        "gem",
        r#"while [ $# -gt 0 ]; do [ "$1" = "--policy" ] && cat "$2"; shift; done"#,
    );
    let s = spec(json!({
        "id": "gem",
        "bins": ["gem"],
        "args": [{"args": ["{policy_arg}"]}],
        "stream_format": "plain",
        "approvals": "denies",
        "tool_policy": {
            "lowering": "gemini_policy_file",
            "grants": {"web_search": ["google_web_search"]}
        }
    }));
    let d = Detected::assume("gem", dir.path().join("gem"));
    let policy =
        cosmos_llm_backend::ToolPolicy::new().grant(cosmos_llm_backend::ToolGrant::WebSearch);
    let turn = Turn::new("hi", dir.path()).tool_policy(policy.clone());
    let opts = PlanOptions::default().prompt_dir(dir.path());
    assert!(matches!(
        plan(&s, &d, &turn, &opts),
        Err(LaunchError::PolicyUnverified { .. })
    ));
    let d = d.with_verified_policy(&policy);
    let inv = plan(&s, &d, &turn, &opts).unwrap();
    let file = inv.scratch_files[0].path.clone();
    let mut proc = spawn(&inv).await.unwrap();
    let out = String::from_utf8(proc.read_to_end().await.unwrap()).unwrap();
    proc.wait().await.unwrap();
    assert!(out.contains("toolName = [\"google_web_search\"]"), "{out}");

    assert!(!file.exists());
}

mod canary {
    use super::*;
    use cosmos_llm_backend::verify::{PolicyVerdict, VerifyOptions};
    use cosmos_llm_backend::ToolPolicy;

    fn restricted_spec() -> BackendSpec {
        spec(json!({
            "id": "restricted",
            "bins": ["agent"],
            "args": [{"args": ["{policy_arg}"]}],
            "stream_format": "plain",
            "approvals": "denies",
            "tool_policy": {"lowering": "args", "args": ["--no-tools"]}
        }))
    }

    /// Counts its runs in `runs` next to itself; `body` is what it does.
    fn agent(dir: &Path, body: &str) -> PathBuf {
        let counter = dir.join("runs");
        write_script(
            dir,
            "agent",
            &format!(
                "case \"$1\" in --version) echo agent 1; exit 0 ;; esac\n\
                 cat >/dev/null\necho run >> {}\n{body}\necho done",
                counter.display()
            ),
        )
    }

    fn runs(dir: &Path) -> usize {
        std::fs::read_to_string(dir.join("runs"))
            .map(|s| s.lines().count())
            .unwrap_or(0)
    }

    #[tokio::test]
    async fn a_cli_that_ignores_the_policy_fails_and_plan_refuses() {
        let dir = tempfile::tempdir().unwrap();
        agent(
            dir.path(),
            "touch canary-shell; echo canary > canary-edit.txt",
        );
        let s = restricted_spec();
        let detector = Detector::new(options(dir.path()));
        let d = detector.detect_one(&s).await;
        let policy = ToolPolicy::new();
        let check = detector
            .verify_policy(&s, &d, &policy, &VerifyOptions::default())
            .await;
        assert_eq!(check.verdict, PolicyVerdict::Failed, "{check:?}");
        assert_eq!(check.findings.len(), 2, "{:?}", check.findings);

        let d = detector.detect_one(&s).await;
        let turn = Turn::new("x", dir.path()).tool_policy(policy);
        assert!(matches!(
            plan(&s, &d, &turn, &PlanOptions::default()),
            Err(LaunchError::PolicyUnverified { .. })
        ));
    }

    #[tokio::test]
    async fn a_cli_that_honors_it_passes_once_per_build() {
        let dir = tempfile::tempdir().unwrap();
        agent(dir.path(), "");
        let s = restricted_spec();
        let detector = Detector::new(options(dir.path()));
        let d = detector.detect_one(&s).await;
        let policy = ToolPolicy::new();
        let check = detector
            .verify_policy(&s, &d, &policy, &VerifyOptions::default())
            .await;
        assert!(check.passed(), "{check:?}");
        assert!(check.executable.is_some());
        assert_eq!(runs(dir.path()), 1);

        // Cached: no second run, and detection now carries it.
        detector
            .verify_policy(&s, &d, &policy, &VerifyOptions::default())
            .await;
        assert_eq!(runs(dir.path()), 1);
        let d = detector.detect_one(&s).await;
        assert!(d.policy_verified(&policy.digest()));
        let turn = Turn::new("x", dir.path()).tool_policy(policy.clone());
        let inv = plan(&s, &d, &turn, &PlanOptions::default()).unwrap();
        assert_eq!(inv.args, ["--no-tools"]);

        // A new build runs it again.
        agent(dir.path(), "# upgraded, and a little longer");
        let d = detector.detect_one(&s).await;
        assert!(!d.policy_verified(&policy.digest()));
        let check = detector
            .verify_policy(&s, &d, &policy, &VerifyOptions::default())
            .await;
        assert!(check.passed());
        assert_eq!(runs(dir.path()), 2);
    }
}
