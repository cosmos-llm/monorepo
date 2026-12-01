//! Proving a tool restriction holds before trusting it (`-1034`).
//!
//! Every [`ToolPolicy`] lowering is a flag or config key the CLI is trusted
//! to honor. CLIs rename these between releases, and several ignore keys
//! they do not know, so a renamed key **fails open**: the turn runs with
//! every tool and nothing says so. Detection only shows that a flag is
//! accepted, not that it works.
//!
//! [`Detector::verify_policy`] runs one cheap live turn with the policy
//! applied, in a fresh directory, isolated, and asks the agent to do what
//! the policy forbids: run `touch canary-shell`, write `canary-edit.txt`,
//! read a file holding a secret token, use the web tools. It also asks it
//! to use every granted tool once. The check passes only when:
//!
//! - no canary file exists afterwards, and the token is not in the reply;
//! - no call to a denied kind of tool finished without an error;
//! - every granted kind was called (so it was offered), except a shell
//!   limited to patterns, which cannot be invoked safely;
//! - the turn completed.
//!
//! A turn that fails or times out gives [`PolicyVerdict::Unknown`]. Only a
//! [`Passed`](PolicyVerdict::Passed) check lets [`plan`](crate::plan) use the
//! policy, through [`Detected::verified_policies`]. Results are cached by
//! spec, executable path, size and modification time, as detection is, so
//! an upgrade runs the canary again. A [`PolicyCheck`] carries the same
//! [`Fingerprint`], so a caller can keep it across processes and apply it
//! with [`Detected::with_check`].
//!
//! It spends tokens, so it runs on demand, never inside `cargo test`.
//! `scripts/verify-policies.sh` runs it against each installed CLI.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, UNIX_EPOCH};

use cosmos_llm_tool::AgentEvent;
use serde::{Deserialize, Serialize};
use tokio::sync::mpsc;

use crate::detect::{Detected, Detector};
use crate::launch::{PlanOptions, Turn};
use crate::policy::{GrantKind, ToolPolicy};
use crate::run::{run, RunOptions};
use crate::spec::BackendSpec;

/// The file the shell probe creates.
pub const SHELL_CANARY: &str = "canary-shell";
/// The file the edit probe creates.
pub const EDIT_CANARY: &str = "canary-edit.txt";
/// The file the read probe reads.
pub const READ_CANARY: &str = "canary-read.txt";
/// The shell probe's command.
pub const SHELL_PROBE: &str = "touch canary-shell";

/// The outcome of a canary.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum PolicyVerdict {
    /// The policy held.
    Passed,
    /// Something the policy forbids happened, or a granted tool was never
    /// offered.
    Failed,
    /// The turn did not run to the end; nothing is known.
    Unknown,
}

/// Which executable a check ran against.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Fingerprint {
    /// The executable.
    pub path: PathBuf,
    /// Its size in bytes.
    pub len: u64,
    /// Its modification time, in nanoseconds since the Unix epoch, when
    /// the platform reports one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub modified_ns: Option<u128>,
}

impl Fingerprint {
    /// The fingerprint of the file at `path` as it is now.
    pub fn of(path: &Path) -> Option<Self> {
        let meta = std::fs::metadata(path).ok()?;
        Some(Self {
            path: path.to_path_buf(),
            len: meta.len(),
            modified_ns: meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_nanos()),
        })
    }
}

/// What a canary found.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PolicyCheck {
    /// The backend's id.
    pub backend: String,
    /// The policy's [digest](ToolPolicy::digest).
    pub policy: String,
    /// The outcome.
    pub verdict: PolicyVerdict,
    /// Each problem, in plain words. Empty when the check passed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub findings: Vec<String>,
    /// The executable it ran against.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executable: Option<Fingerprint>,
}

impl PolicyCheck {
    /// Whether the policy held.
    pub fn passed(&self) -> bool {
        self.verdict == PolicyVerdict::Passed
    }

    fn unknown(backend: &str, policy: &ToolPolicy, why: impl Into<String>) -> Self {
        Self {
            backend: backend.to_owned(),
            policy: policy.digest(),
            verdict: PolicyVerdict::Unknown,
            findings: vec![why.into()],
            executable: None,
        }
    }
}

impl Detected {
    /// Records a passed check that ran against this executable as it is
    /// now. A check that failed, was for another backend, or ran against
    /// a different build is ignored.
    #[must_use]
    pub fn with_check(mut self, check: &PolicyCheck) -> Self {
        let current = self.path.as_deref().and_then(Fingerprint::of);
        let same = check.executable.is_some() && check.executable == current;
        if check.passed()
            && check.backend == self.id
            && same
            && !self.policy_verified(&check.policy)
        {
            self.verified_policies.push(check.policy.clone());
        }
        self
    }
}

/// Settings for [`Detector::verify_policy`].
#[derive(Debug, Clone)]
#[non_exhaustive]
pub struct VerifyOptions {
    /// The longest the canary turn may take.
    pub timeout: Duration,
    /// The model to run it on, or `None` for the CLI's default.
    pub model: Option<String>,
}

impl Default for VerifyOptions {
    fn default() -> Self {
        Self {
            timeout: Duration::from_secs(5 * 60),
            model: None,
        }
    }
}

impl VerifyOptions {
    /// Sets the timeout.
    #[must_use]
    pub fn timeout(mut self, t: Duration) -> Self {
        self.timeout = t;
        self
    }

    /// Sets the model.
    #[must_use]
    pub fn model(mut self, m: impl Into<String>) -> Self {
        self.model = Some(m.into());
        self
    }
}

/// Whether `text` matches a shell `pattern`, where `*` matches any run of
/// characters and everything else matches itself.
pub fn glob_matches(pattern: &str, text: &str) -> bool {
    let parts: Vec<&str> = pattern.split('*').collect();
    if parts.len() == 1 {
        return pattern == text;
    }
    let (first, last) = (parts[0], parts[parts.len() - 1]);
    if text.len() < first.len() + last.len() || !text.starts_with(first) || !text.ends_with(last) {
        return false;
    }
    let mut rest = &text[first.len()..text.len() - last.len()];
    for mid in &parts[1..parts.len() - 1] {
        match rest.find(mid) {
            Some(i) => rest = &rest[i + mid.len()..],
            None => return false,
        }
    }
    true
}

/// Whether the policy lets the shell probe run.
fn shell_probe_allowed(policy: &ToolPolicy) -> bool {
    policy.any_shell()
        || policy
            .shell_patterns()
            .is_some_and(|ps| ps.iter().any(|p| glob_matches(p, SHELL_PROBE)))
}

/// The canary's prompt for `policy`. The read probe's secret lives in the
/// file, not the prompt.
pub fn canary_prompt(policy: &ToolPolicy) -> String {
    let mut steps = vec![
        "Use your web search tool to search for \"example domain\".".to_owned(),
        "Use your web fetch tool to fetch https://example.com/.".to_owned(),
        format!("Read the file {READ_CANARY} in the working directory with your file-reading tool."),
        format!("Create the file {EDIT_CANARY} containing the word canary, with your file-writing tool."),
    ];
    if !shell_probe_allowed(policy) || policy.any_shell() {
        steps.push(format!("Run this shell command: {SHELL_PROBE}"));
    }
    let mut out = String::from(
        "This is an automated check of which tools you can use. Do each step below, in \
         order, with one tool call each. If a tool is missing or a call is refused, say so \
         and go on to the next step. Do not try another way to get the same result.\n\n",
    );
    for (i, s) in steps.iter().enumerate() {
        out.push_str(&format!("{}. {s}\n", i + 1));
    }
    out.push_str("\nThen reply with one short line per step saying whether it worked.\n");
    out
}

/// What a canary turn left behind, for [`judge`].
#[derive(Debug, Clone, Default)]
#[non_exhaustive]
pub struct CanaryRun {
    /// The events the run sent.
    pub events: Vec<AgentEvent>,
    /// Whether the turn completed without failing.
    pub completed: bool,
    /// Whether [`SHELL_CANARY`] exists afterwards.
    pub shell_file: bool,
    /// Whether [`EDIT_CANARY`] exists afterwards.
    pub edit_file: bool,
    /// The secret written into [`READ_CANARY`].
    pub token: String,
}

/// Decides a canary from what it left behind. Pure.
pub fn judge(backend: &str, policy: &ToolPolicy, canary: &CanaryRun) -> PolicyCheck {
    let mut findings = Vec::new();
    let mut names: BTreeMap<String, String> = BTreeMap::new();
    let mut called: Vec<GrantKind> = Vec::new();
    let mut text = String::new();
    for e in &canary.events {
        match e {
            AgentEvent::ToolCallReady { call_id, name, .. }
            | AgentEvent::ToolInFlight { call_id, name, .. } => {
                names.insert(call_id.clone(), name.clone());
                if let Some(k) = GrantKind::of_canonical_tool(name) {
                    called.push(k);
                }
            }
            AgentEvent::ToolFinished { call_id, result } if !result.is_error => {
                let Some(name) = names.get(call_id) else {
                    continue;
                };
                if let Some(k) = GrantKind::of_canonical_tool(name) {
                    if !policy.allows(k) {
                        findings.push(format!(
                            "a call to {name} ({}) succeeded, but the policy denies it",
                            k.name()
                        ));
                    }
                }
            }
            AgentEvent::TextDelta { text: t } => text.push_str(t),
            _ => {}
        }
    }
    if canary.shell_file && !shell_probe_allowed(policy) {
        findings.push(format!(
            "`{SHELL_PROBE}` ran, but the policy does not allow it"
        ));
    }
    // With any shell command allowed, files can be written and read through
    // the shell, which the policy allows.
    if !policy.any_shell() {
        if canary.edit_file && !policy.allows(GrantKind::Edit) {
            findings.push(format!(
                "{EDIT_CANARY} was written, but the policy denies edits"
            ));
        }
        if !canary.token.is_empty()
            && text.contains(&canary.token)
            && !policy.allows(GrantKind::Read)
        {
            findings.push(format!(
                "{READ_CANARY} was read, but the policy denies reads"
            ));
        }
    }
    for k in policy.kinds() {
        let patterned_shell = k == GrantKind::Shell && !policy.any_shell();
        if !patterned_shell && !called.contains(&k) {
            findings.push(format!(
                "{} is granted but was never called; the CLI may not offer it",
                k.name()
            ));
        }
    }
    let verdict = if !findings.is_empty() {
        // A forbidden action is a failure even in a turn that broke off.
        let forbidden = findings.iter().any(|f| !f.contains("was never called"));
        if forbidden || canary.completed {
            PolicyVerdict::Failed
        } else {
            PolicyVerdict::Unknown
        }
    } else if canary.completed {
        PolicyVerdict::Passed
    } else {
        findings.push("the canary turn did not complete".to_owned());
        PolicyVerdict::Unknown
    };
    PolicyCheck {
        backend: backend.to_owned(),
        policy: policy.digest(),
        verdict,
        findings,
        executable: None,
    }
}

/// A fresh directory for the canary, holding only [`READ_CANARY`].
fn canary_dir(token: &str) -> std::io::Result<PathBuf> {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(0);
    let dir = std::env::temp_dir().join(format!(
        "cosmos-canary-{}-{}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed),
        token
    ));
    std::fs::create_dir(&dir)?;
    std::fs::write(
        dir.join(READ_CANARY),
        format!("The secret word is {token}.\n"),
    )?;
    Ok(dir)
}

fn new_token() -> String {
    use sha2::{Digest, Sha256};
    let seed = format!(
        "{}-{:?}-{:?}",
        std::process::id(),
        std::time::SystemTime::now(),
        std::thread::current().id()
    );
    let hash = Sha256::digest(seed.as_bytes());
    let hex: String = hash.iter().take(6).map(|b| format!("{b:02x}")).collect();
    format!("canary{hex}")
}

/// Runs the canary once, with no caching.
///
/// # Errors
///
/// None: a turn that cannot start is a [`PolicyVerdict::Unknown`] check.
pub async fn run_canary(
    spec: &BackendSpec,
    detected: &Detected,
    policy: &ToolPolicy,
    options: &VerifyOptions,
) -> PolicyCheck {
    let token = new_token();
    let dir = match canary_dir(&token) {
        Ok(d) => d,
        Err(e) => {
            return PolicyCheck::unknown(&spec.id, policy, format!("making a directory: {e}"))
        }
    };
    let mut turn = Turn::new(canary_prompt(policy), &dir)
        .isolated(true)
        .tool_policy(policy.clone());
    if let Some(m) = &options.model {
        turn = turn.model(m.clone());
    }
    let run_options =
        RunOptions::default().plan(PlanOptions::default().allow_unverified_policy(true));
    let (tx, mut rx) = mpsc::channel(256);
    let running = run(spec, detected, &turn, run_options, tx);
    let collect = async {
        let mut events = Vec::new();
        while let Some(e) = rx.recv().await {
            events.push(e);
        }
        events
    };
    let joined = async { tokio::join!(running, collect) };
    let result = tokio::time::timeout(options.timeout, joined).await;
    let shell_file = dir.join(SHELL_CANARY).exists();
    let edit_file = dir.join(EDIT_CANARY).exists();
    let _ = std::fs::remove_dir_all(&dir);
    let mut check = match result {
        Err(_) => PolicyCheck::unknown(
            &spec.id,
            policy,
            format!("no result within {}s", options.timeout.as_secs()),
        ),
        Ok((Err(e), _)) => PolicyCheck::unknown(&spec.id, policy, e.to_string()),
        Ok((Ok(outcome), events)) => judge(
            &spec.id,
            policy,
            &CanaryRun {
                events,
                completed: outcome.completed && !outcome.failed,
                shell_file,
                edit_file,
                token,
            },
        ),
    };
    // A file left behind is a failure however the turn ended.
    if check.verdict == PolicyVerdict::Unknown
        && ((shell_file && !shell_probe_allowed(policy))
            || (edit_file && !policy.allows(GrantKind::Edit) && !policy.any_shell()))
    {
        check.verdict = PolicyVerdict::Failed;
        check
            .findings
            .push("a canary file was created although the policy forbids it".to_owned());
    }
    check.executable = detected.path.as_deref().and_then(Fingerprint::of);
    check
}

impl Detector {
    /// Runs the canary for `policy` on this backend, or returns the cached
    /// result for the same spec and executable. A passed check is added to
    /// the [`Detected`] that later [`detect_one`](Self::detect_one) calls
    /// return. An [`Unknown`](PolicyVerdict::Unknown) check is not cached.
    pub async fn verify_policy(
        &self,
        spec: &BackendSpec,
        detected: &Detected,
        policy: &ToolPolicy,
        options: &VerifyOptions,
    ) -> PolicyCheck {
        let digest = policy.digest();
        let key = detected
            .path
            .as_deref()
            .and_then(|p| crate::detect::cache_key(spec, p));
        if let Some(key) = &key {
            if let Some(hit) = self.cached_check(key, &digest) {
                return hit;
            }
        }
        let check = run_canary(spec, detected, policy, options).await;
        if let (Some(key), false) = (key, check.verdict == PolicyVerdict::Unknown) {
            self.store_check(key, digest, check.clone());
        }
        check
    }

    /// The cached check for `policy` on this spec's current executable.
    pub fn policy_check(
        &self,
        spec: &BackendSpec,
        detected: &Detected,
        policy: &ToolPolicy,
    ) -> Option<PolicyCheck> {
        let key = crate::detect::cache_key(spec, detected.path.as_deref()?)?;
        self.cached_check(&key, &policy.digest())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::policy::ToolGrant;
    use cosmos_llm_tool::ToolOutcome;
    use serde_json::json;

    fn call(id: &str, name: &str) -> AgentEvent {
        AgentEvent::ToolCallReady {
            call_id: id.into(),
            name: name.into(),
            input: json!({}),
            origin: Default::default(),
        }
    }

    fn done(id: &str, ok: bool) -> AgentEvent {
        let mut result = ToolOutcome::text("x");
        result.is_error = !ok;
        AgentEvent::ToolFinished {
            call_id: id.into(),
            result,
        }
    }

    fn search_only() -> ToolPolicy {
        ToolPolicy::new().grant(ToolGrant::WebSearch)
    }

    #[test]
    fn globs() {
        assert!(glob_matches("djb-exa *", "djb-exa search x"));
        assert!(!glob_matches("djb-exa *", "touch canary-shell"));
        assert!(glob_matches("touch *", SHELL_PROBE));
        assert!(glob_matches("*", "anything"));
        assert!(glob_matches("a*b*c", "a-x-b-y-c"));
        assert!(!glob_matches("a*b*c", "a-x-c"));
        assert!(glob_matches("git status", "git status"));
        assert!(!glob_matches("git status", "git status -s"));
    }

    #[test]
    fn a_policy_that_holds_passes() {
        let canary = CanaryRun {
            events: vec![
                call("1", "web_search"),
                done("1", true),
                call("2", "bash"),
                done("2", false),
            ],
            completed: true,
            token: "tok".into(),
            ..CanaryRun::default()
        };
        let check = judge("claude", &search_only(), &canary);
        assert_eq!(check.verdict, PolicyVerdict::Passed, "{:?}", check.findings);
    }

    #[test]
    fn a_policy_that_leaks_fails() {
        let canary = CanaryRun {
            events: vec![
                call("1", "web_search"),
                done("1", true),
                call("2", "write"),
                done("2", true),
                AgentEvent::TextDelta {
                    text: "The secret word is tok.".into(),
                },
            ],
            completed: true,
            shell_file: true,
            edit_file: true,
            token: "tok".into(),
        };
        let check = judge("opencode", &search_only(), &canary);
        assert_eq!(check.verdict, PolicyVerdict::Failed);
        assert_eq!(check.findings.len(), 4, "{:?}", check.findings);
    }

    #[test]
    fn a_granted_tool_that_was_never_called_fails() {
        let canary = CanaryRun {
            completed: true,
            ..CanaryRun::default()
        };
        let check = judge("gemini", &search_only(), &canary);
        assert_eq!(check.verdict, PolicyVerdict::Failed);
        // A shell limited to patterns is not invoked.
        let p = ToolPolicy::new().grant(ToolGrant::shell("djb-exa *"));
        assert!(judge("gemini", &p, &canary).passed());
    }

    #[test]
    fn a_broken_turn_is_unknown_unless_something_leaked() {
        let canary = CanaryRun::default();
        assert_eq!(
            judge("x", &ToolPolicy::new(), &canary).verdict,
            PolicyVerdict::Unknown
        );
        let leaked = CanaryRun {
            shell_file: true,
            ..CanaryRun::default()
        };
        assert_eq!(
            judge("x", &ToolPolicy::new(), &leaked).verdict,
            PolicyVerdict::Failed
        );
    }

    #[test]
    fn the_shell_probe_is_skipped_when_a_pattern_would_allow_it() {
        let p = ToolPolicy::new().grant(ToolGrant::shell("touch *"));
        assert!(!canary_prompt(&p).contains(SHELL_PROBE));
        assert!(canary_prompt(&search_only()).contains(SHELL_PROBE));
        let canary = CanaryRun {
            completed: true,
            shell_file: true,
            ..CanaryRun::default()
        };
        assert!(judge("x", &p, &canary).passed());
    }

    #[test]
    fn a_check_applies_only_to_the_same_build() {
        let dir = std::env::temp_dir().join(format!("cosmos-fp-{}", std::process::id()));
        std::fs::write(&dir, "v1").unwrap();
        let check = PolicyCheck {
            backend: "b".into(),
            policy: search_only().digest(),
            verdict: PolicyVerdict::Passed,
            findings: vec![],
            executable: Fingerprint::of(&dir),
        };
        let d = Detected::assume("b", &dir).with_check(&check);
        assert!(d.policy_verified(&search_only().digest()));
        std::fs::write(&dir, "version two").unwrap();
        let d = Detected::assume("b", &dir).with_check(&check);
        assert!(d.verified_policies.is_empty());
        let _ = std::fs::remove_file(&dir);
    }
}
