//! A backend turn as a predict [`LanguageModel`] (`-1033`, feature
//! `predict`): signature-driven calls through the agent CLI the user
//! already has, on its subscription, instead of an HTTP provider.
//!
//! Each call is a model call, not an agent session:
//!
//! - **Isolated** by default ([`Turn::isolated`]): no user settings, global
//!   instructions, hooks or MCP servers where the CLI can drop them, no
//!   saved session, and a fresh empty working directory.
//! - **No tools** unless a [`ToolPolicy`] is given. The turn then runs with
//!   an empty policy, so the CLI's built-in tools are switched off; a CLI
//!   that cannot switch them off (Codex) is refused rather than run with
//!   them. A given policy is checked by its canary ([`crate::verify`]) on
//!   first use.
//! - **Messages** become one prompt. The system message goes through the
//!   CLI's own system-prompt flag where the spec has one, else at the top;
//!   later messages (predict's correction turn) are rendered as a
//!   transcript. The prompt goes by stdin.
//! - **Errors** are wrapped in [`ClassifiedError`], so
//!   [`PredictError::is_retryable`] reads them: not installed, not logged
//!   in, a usage limit or a refused launch are permanent; a crash, a
//!   timeout or a missing result are transient.
//!
//! [`identity`](LanguageModel::identity) is `backend:<id>`, so a cached
//! reply is never served across backends.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use cosmos_llm_adapter::Message;
use cosmos_llm_predict::{
    CallOptions, ClassifiedError, Completion, LanguageModel, PredictError, Usage,
};
use cosmos_llm_tool::AgentEvent;
use futures_util::future::BoxFuture;
use tokio::sync::{mpsc, Semaphore};

use crate::detect::{AuthStatus, DetectOptions, Detected, Detector};
use crate::launch::{plan, PlanOptions, Turn};
use crate::policy::ToolPolicy;
use crate::registry::Registry;
use crate::run::{run_invocation, RunOptions};
use crate::spec::{BackendSpec, Condition};
use crate::verify::VerifyOptions;

/// Turns at once per backend id, unless [`HarnessModel::concurrency`] says
/// otherwise. Some CLIs serialize on their own lock files.
pub const DEFAULT_CONCURRENCY: usize = 3;

/// What went wrong in a [`HarnessModel`] call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum HarnessErrorKind {
    /// The CLI is not installed or not on `PATH`.
    NotInstalled,
    /// The CLI is not logged in.
    NotLoggedIn,
    /// A usage limit, quota or credit balance ran out.
    UsageLimit,
    /// The turn could not be planned: a policy the CLI cannot express or
    /// that failed its canary, or a CLI that cannot switch off its tools.
    Refused,
    /// The CLI failed or exited early.
    Crashed,
    /// No reply within the timeout.
    TimedOut,
    /// The turn ended without a final reply.
    NoResult,
}

impl HarnessErrorKind {
    /// Whether the same call could succeed if run again.
    pub fn retryable(self) -> bool {
        matches!(self, Self::Crashed | Self::TimedOut | Self::NoResult)
    }
}

/// A failed [`HarnessModel`] call.
#[derive(Debug, Clone, thiserror::Error)]
#[error("{backend}: {message}")]
#[non_exhaustive]
pub struct HarnessError {
    /// The backend's id.
    pub backend: String,
    /// What kind of failure.
    pub kind: HarnessErrorKind,
    /// What went wrong, with the tail of the CLI's stderr when there is one.
    pub message: String,
}

impl HarnessError {
    fn new(backend: &str, kind: HarnessErrorKind, message: impl Into<String>) -> Self {
        Self {
            backend: backend.to_owned(),
            kind,
            message: message.into(),
        }
    }

    /// Whether the same call could succeed if run again.
    pub fn retryable(&self) -> bool {
        self.kind.retryable()
    }

    /// As a predict error whose classification predict can read.
    pub fn into_predict(self) -> PredictError {
        let retryable = self.retryable();
        PredictError::Model(Box::new(ClassifiedError::new(self, retryable)))
    }
}

/// The kind of an `Error` event's message: usage limits and missing logins
/// are permanent; anything else is assumed to be a crash.
pub fn classify_message(message: &str) -> HarnessErrorKind {
    let m = message.to_ascii_lowercase();
    const LIMITS: &[&str] = &[
        "usage limit",
        "rate limit reached",
        "quota",
        "credit balance",
        "limit will reset",
        "insufficient credits",
        "out of credits",
    ];
    const AUTH: &[&str] = &[
        "not logged in",
        "please run /login",
        "invalid api key",
        "authentication failed",
        "failed to authenticate",
        "unauthorized",
        "login required",
    ];
    if LIMITS.iter().any(|p| m.contains(p)) {
        HarnessErrorKind::UsageLimit
    } else if AUTH.iter().any(|p| m.contains(p)) {
        HarnessErrorKind::NotLoggedIn
    } else {
        HarnessErrorKind::Crashed
    }
}

/// Called with a note about a call: request settings the CLI cannot take,
/// which were dropped rather than sent.
pub type DebugHook = Arc<dyn Fn(&str) + Send + Sync>;

/// An installed agent CLI used for single model calls.
///
/// # Examples
///
/// ```no_run
/// # async fn demo() -> Result<(), Box<dyn std::error::Error>> {
/// use cosmos_llm_backend::harness::HarnessModel;
/// use cosmos_llm_predict::{CallOptions, LanguageModel};
/// use cosmos_llm_adapter::Message;
///
/// let model = HarnessModel::builtin("claude")?;
/// let reply = model
///     .complete(
///         &[Message::new("system", "Answer in one word."), Message::new("user", "Capital of France?")],
///         &CallOptions { model: Some("sonnet".into()), ..Default::default() },
///     )
///     .await?;
/// println!("{}", reply.text);
/// # Ok(()) }
/// ```
#[derive(Clone)]
pub struct HarnessModel {
    spec: BackendSpec,
    detector: Arc<Detector>,
    policy: Option<ToolPolicy>,
    timeout: Duration,
    isolated: bool,
    cwd: Option<PathBuf>,
    slots: Arc<Semaphore>,
    verify: VerifyOptions,
    trust_policy: bool,
    debug: Option<DebugHook>,
}

impl std::fmt::Debug for HarnessModel {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HarnessModel")
            .field("backend", &self.spec.id)
            .field("policy", &self.policy)
            .field("timeout", &self.timeout)
            .field("isolated", &self.isolated)
            .field("cwd", &self.cwd)
            .finish_non_exhaustive()
    }
}

/// The shared semaphore for a backend id.
fn slots_for(id: &str) -> Arc<Semaphore> {
    static SLOTS: OnceLock<Mutex<HashMap<String, Arc<Semaphore>>>> = OnceLock::new();
    SLOTS
        .get_or_init(Default::default)
        .lock()
        .expect("slots lock")
        .entry(id.to_owned())
        .or_insert_with(|| Arc::new(Semaphore::new(DEFAULT_CONCURRENCY)))
        .clone()
}

impl HarnessModel {
    /// A model over `spec`: isolated, without tools, a 20-minute timeout,
    /// and the per-backend concurrency limit.
    pub fn new(spec: BackendSpec) -> Self {
        Self {
            slots: slots_for(&spec.id),
            spec,
            detector: Arc::new(Detector::new(DetectOptions::default())),
            policy: None,
            timeout: Duration::from_secs(20 * 60),
            isolated: true,
            cwd: None,
            verify: VerifyOptions::default(),
            trust_policy: false,
            debug: None,
        }
    }

    /// A model over the built-in spec with this id.
    ///
    /// # Errors
    ///
    /// [`HarnessError`] when there is no such built-in spec.
    pub fn builtin(id: &str) -> Result<Self, HarnessError> {
        Registry::builtin()
            .get(id)
            .cloned()
            .map(Self::new)
            .ok_or_else(|| {
                HarnessError::new(id, HarnessErrorKind::NotInstalled, "no built-in spec")
            })
    }

    /// Lets the agent use these tools. Without a policy the call has none.
    /// Either way the policy (the empty one included) is checked by a
    /// canary on first use, unless [`trust_policy`](Self::trust_policy).
    #[must_use]
    pub fn policy(mut self, policy: ToolPolicy) -> Self {
        self.policy = Some(policy);
        self
    }

    /// Applies the policy without a canary, taking the CLI's word.
    #[must_use]
    pub fn trust_policy(mut self, on: bool) -> Self {
        self.trust_policy = on;
        self
    }

    /// Settings for the canary run on first use of a policy.
    #[must_use]
    pub fn verify_options(mut self, options: VerifyOptions) -> Self {
        self.verify = options;
        self
    }

    /// How long one call may take before it is killed.
    #[must_use]
    pub fn timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    /// Whether turns are isolated from the user's setup (default on).
    #[must_use]
    pub fn isolated(mut self, on: bool) -> Self {
        self.isolated = on;
        self
    }

    /// The working directory. Without one, an isolated turn gets a fresh
    /// empty directory and any other turn the process's current directory.
    #[must_use]
    pub fn cwd(mut self, dir: impl Into<PathBuf>) -> Self {
        self.cwd = Some(dir.into());
        self
    }

    /// Turns at once for this model, instead of the shared per-backend
    /// limit.
    #[must_use]
    pub fn concurrency(mut self, n: usize) -> Self {
        self.slots = Arc::new(Semaphore::new(n.max(1)));
        self
    }

    /// Detection (and canary results) shared with other models.
    #[must_use]
    pub fn detector(mut self, detector: Arc<Detector>) -> Self {
        self.detector = detector;
        self
    }

    /// Where notes about dropped request settings go.
    #[must_use]
    pub fn on_debug(mut self, hook: DebugHook) -> Self {
        self.debug = Some(hook);
        self
    }

    /// The backend's id.
    pub fn backend(&self) -> &str {
        &self.spec.id
    }

    fn note(&self, message: &str) {
        if let Some(h) = &self.debug {
            h(message);
        }
    }

    /// The turn for one call, before planning.
    fn turn(&self, messages: &[Message], options: &CallOptions, detected: &Detected) -> Turn {
        let (system, prompt) = render(messages);
        let cwd = match (&self.cwd, self.isolated) {
            (Some(d), _) => d.clone(),
            (None, true) => PathBuf::new(),
            (None, false) => std::env::current_dir().unwrap_or_else(|_| std::env::temp_dir()),
        };
        let mut turn = Turn::new(prompt, cwd).isolated(self.isolated);
        if let Some(s) = system {
            turn = turn.system_prompt(s);
        }
        match &self.policy {
            Some(p) => turn = turn.tool_policy(p.clone()),
            None => turn = turn.uses_tools(false),
        }
        if let Some(m) = options.model.as_deref().filter(|m| !m.is_empty()) {
            turn = turn.model(m);
        }
        let mut dropped = Vec::new();
        for (key, value) in &options.extra {
            match (key.as_str(), value.get("effort").and_then(|e| e.as_str())) {
                ("reasoning", Some(effort)) => {
                    if takes_effort(&self.spec, detected) {
                        turn = turn.effort(effort);
                    } else {
                        dropped.push("reasoning.effort".to_owned());
                    }
                }
                _ => dropped.push(key.clone()),
            }
        }
        if options.temperature.is_some() {
            dropped.push("temperature".to_owned());
        }
        if options.max_tokens.is_some() {
            dropped.push("max_tokens".to_owned());
        }
        if !dropped.is_empty() {
            self.note(&format!(
                "{}: not sent, the CLI cannot take them: {}",
                self.spec.id,
                dropped.join(", ")
            ));
        }
        turn
    }

    async fn call(
        &self,
        messages: &[Message],
        options: &CallOptions,
    ) -> Result<Completion, HarnessError> {
        use HarnessErrorKind as K;
        let id = self.spec.id.as_str();
        let _slot = self
            .slots
            .acquire()
            .await
            .map_err(|_| HarnessError::new(id, K::Crashed, "shutting down"))?;

        let detected = self.detector.detect_one(&self.spec).await;
        if !detected.available {
            return Err(HarnessError::new(
                id,
                K::NotInstalled,
                format!(
                    "`{}` is not installed or not on PATH",
                    self.spec.display_name()
                ),
            ));
        }
        if detected.auth == AuthStatus::Missing {
            return Err(HarnessError::new(
                id,
                K::NotLoggedIn,
                format!("`{}` is not logged in", self.spec.display_name()),
            ));
        }
        let turn = self.turn(messages, options, &detected);
        // Planned first, so an inexpressible policy is refused before any
        // tokens go on a canary; the canary below is what makes it safe.
        let plan_options = PlanOptions::default().allow_unverified_policy(true);
        let inv = plan(&self.spec, &detected, &turn, &plan_options)
            .map_err(|e| HarnessError::new(id, K::Refused, e.to_string()))?;
        if self.policy.is_none() && inv.policy.is_none() {
            return Err(HarnessError::new(
                id,
                K::Refused,
                "it cannot switch off its built-in tools, and no tool policy was given",
            ));
        }
        // "No tools" is a policy too (the empty one), and a renamed flag
        // would hand the call every tool, so it gets the same canary.
        let policy = self.policy.clone().unwrap_or_default();
        if !self.trust_policy && !detected.policy_verified(&policy.digest()) {
            let check = self
                .detector
                .verify_policy(&self.spec, &detected, &policy, &self.verify)
                .await;
            if !check.passed() {
                return Err(HarnessError::new(
                    id,
                    K::Refused,
                    format!(
                        "the tool policy's canary did not pass ({:?}): {}",
                        check.verdict,
                        check.findings.join("; ")
                    ),
                ));
            }
        }

        let (tx, mut rx) = mpsc::channel(256);
        let running = run_invocation(&inv, self.spec.stream_format, RunOptions::default(), tx);
        let collect = async {
            let mut text = String::new();
            let mut usage = None;
            let mut error: Option<String> = None;
            while let Some(event) = rx.recv().await {
                match event {
                    // Only the text after the last tool call is the reply.
                    AgentEvent::TurnStarted { .. }
                    | AgentEvent::ToolCallReady { .. }
                    | AgentEvent::ToolInFlight { .. } => text.clear(),
                    AgentEvent::TextDelta { text: t } => text.push_str(&t),
                    AgentEvent::Usage { total, .. } => usage = Some(total),
                    AgentEvent::Error { message, .. } => error = Some(message),
                    _ => {}
                }
            }
            (text, usage, error)
        };
        let joined = async { tokio::join!(running, collect) };
        let (outcome, (text, usage, error)) = tokio::time::timeout(self.timeout, joined)
            .await
            .map_err(|_| {
                HarnessError::new(
                    id,
                    K::TimedOut,
                    format!("no reply within {}s", self.timeout.as_secs()),
                )
            })?;
        let outcome = outcome.map_err(|e| HarnessError::new(id, K::Crashed, e.to_string()))?;
        if let Some(message) = error {
            return Err(HarnessError::new(id, classify_message(&message), message));
        }
        if outcome.failed || !outcome.completed {
            return Err(HarnessError::new(
                id,
                K::NoResult,
                "the turn ended without a result",
            ));
        }
        Ok(Completion {
            text,
            usage: usage.map(|u| Usage {
                prompt_tokens: u32::try_from(u.prompt_tokens).unwrap_or(u32::MAX),
                completion_tokens: u32::try_from(u.completion_tokens).unwrap_or(u32::MAX),
                cost: None,
            }),
            finish_reason: None,
        })
    }
}

/// Whether some `{effort}` rule of `spec` can be emitted for this
/// executable: every capability it requires was detected.
fn takes_effort(spec: &BackendSpec, detected: &Detected) -> bool {
    spec.args.iter().any(|r| {
        r.placeholders().iter().any(|p| p == "effort")
            && r.when.iter().all(|c| match c {
                Condition::Capability { name } => detected.has(name),
                Condition::NotCapability { name } => !detected.has(name),
                _ => true,
            })
    })
}

/// Messages as a system prompt and one prompt. System messages are joined;
/// a single other message is the prompt as is, and several (predict's
/// correction turn) are rendered as a transcript.
pub fn render(messages: &[Message]) -> (Option<String>, String) {
    let mut system = Vec::new();
    let mut convo: Vec<&Message> = Vec::new();
    for m in messages {
        if m.role == "system" {
            system.push(m.content.trim());
        } else {
            convo.push(m);
        }
    }
    let prompt = match convo.as_slice() {
        [only] => only.content.trim().to_owned(),
        many => {
            let mut out = String::new();
            for m in many {
                out.push_str(&format!("<{0}>\n{1}\n</{0}>\n\n", m.role, m.content.trim()));
            }
            out.push_str("Reply as the assistant to the last user message.");
            out
        }
    };
    let system = (!system.is_empty()).then(|| system.join("\n\n"));
    (system, prompt)
}

impl LanguageModel for HarnessModel {
    fn complete<'a>(
        &'a self,
        messages: &'a [Message],
        options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Completion, PredictError>> {
        Box::pin(async move {
            self.call(messages, options)
                .await
                .map_err(HarnessError::into_predict)
        })
    }

    fn identity(&self) -> String {
        format!("backend:{}", self.spec.id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn msg(role: &str, content: &str) -> Message {
        Message::new(role, content)
    }

    #[test]
    fn one_exchange_is_a_system_prompt_and_a_prompt() {
        let (s, p) = render(&[msg("system", "Do X."), msg("user", "brief")]);
        assert_eq!(s.as_deref(), Some("Do X."));
        assert_eq!(p, "brief");
    }

    #[test]
    fn a_correction_turn_is_a_transcript_in_order() {
        let (_, p) = render(&[
            msg("system", "Do X."),
            msg("user", "first"),
            msg("assistant", "bad"),
            msg("user", "fix it"),
        ]);
        let first = p.find("<user>\nfirst").unwrap();
        let bad = p.find("<assistant>\nbad").unwrap();
        let fix = p.find("<user>\nfix it").unwrap();
        assert!(first < bad && bad < fix);
        assert!(p.ends_with("Reply as the assistant to the last user message."));
    }

    #[test]
    fn classification() {
        assert_eq!(
            classify_message("Claude AI usage limit reached|1764612000"),
            HarnessErrorKind::UsageLimit
        );
        assert_eq!(
            classify_message("Not logged in · Please run /login"),
            HarnessErrorKind::NotLoggedIn
        );
        assert_eq!(
            classify_message(
                "Failed to authenticate: this login reached its time limit and cannot be renewed."
            ),
            HarnessErrorKind::NotLoggedIn
        );
        assert_eq!(
            classify_message("exited with code 1: boom"),
            HarnessErrorKind::Crashed
        );
        let limit = HarnessError::new("claude", HarnessErrorKind::UsageLimit, "x").into_predict();
        assert!(!limit.is_retryable());
        let crash = HarnessError::new("claude", HarnessErrorKind::Crashed, "x").into_predict();
        assert!(crash.is_retryable());
    }

    #[test]
    fn identity_differs_per_backend() {
        let a = HarnessModel::builtin("claude").unwrap();
        let b = HarnessModel::builtin("gemini").unwrap();
        assert_eq!(a.identity(), "backend:claude");
        assert_ne!(a.identity(), b.identity());
    }

    #[test]
    fn settings_a_cli_cannot_take_are_reported_not_sent() {
        let notes = Arc::new(Mutex::new(Vec::<String>::new()));
        let sink = notes.clone();
        let m = HarnessModel::builtin("gemini")
            .unwrap()
            .on_debug(Arc::new(move |s| sink.lock().unwrap().push(s.to_owned())));
        let mut options = CallOptions {
            temperature: Some(0.2),
            ..Default::default()
        };
        options
            .extra
            .insert("reasoning".into(), serde_json::json!({"effort": "high"}));
        options.extra.insert(
            "response_format".into(),
            serde_json::json!({"type": "json_object"}),
        );
        let found = Detected::assume("gemini", "/bin/gemini");
        let turn = m.turn(&[msg("user", "hi")], &options, &found);
        assert!(turn.effort.is_none());
        let notes = notes.lock().unwrap();
        assert!(notes[0].contains("reasoning.effort"), "{notes:?}");
        assert!(notes[0].contains("response_format"));
        assert!(notes[0].contains("temperature"));

        let claude = HarnessModel::builtin("claude").unwrap();
        let with = Detected::assume("claude", "/bin/claude").with_capability("effort", true);
        let turn = claude.turn(&[msg("system", "s"), msg("user", "hi")], &options, &with);
        assert_eq!(turn.effort.as_deref(), Some("high"));
        // A CLI without `--effort` drops it, and says so.
        let without = Detected::assume("claude", "/bin/claude");
        assert!(claude
            .turn(&[msg("user", "hi")], &options, &without)
            .effort
            .is_none());
        assert_eq!(turn.system_prompt.as_deref(), Some("s"));
        assert!(turn.isolated && !turn.uses_tools);
    }
}
