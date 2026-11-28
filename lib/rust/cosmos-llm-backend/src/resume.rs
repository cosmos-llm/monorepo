//! Continuing a backend's stored session, and reseeding when that is not
//! safe (`-1130`).
//!
//! A backend that keeps sessions (`ResumeSpec::mode` is not `none`) can be
//! told to continue one, so the prompt only needs the new message. That is
//! only right while the stored session matches the conversation:
//!
//! 1. [`ResumeRecord`] is what was stored after the last turn on this
//!    backend: its session id, model, working directory, the id of the
//!    last message it saw, and the stable prompt's digest.
//! 2. [`ResumeGuard::evaluate`] compares it with the [`ResumeState`] now.
//!    A changed model or directory, a missing cursor, or a conversation
//!    that moved on without this backend (another backend ran, or a
//!    message was edited) gives [`ResumeVerdict::Fresh`] with the reasons.
//! 3. A fresh turn gets the full transcript ([`reseed_prompt`]). A resumed
//!    one gets only the new message, plus the stable prefix if its digest
//!    changed.
//! 4. A resume the backend rejects anyway is caught by [`ResumeFailure`]:
//!    a structured signal first (Claude Code's empty error `result`, an ACP
//!    agent that cannot load the session), the spec's
//!    `rejected_patterns` only as a fallback, and only for a turn that
//!    actually tried to resume and produced nothing.
//!
//! [`run_resumable`] does all of it: on a rejection it drops the rejected
//! attempt's events, sends `AgentEvent::SessionReseeded`, and runs the turn
//! once more, fresh, with the transcript. It never retries twice.
//!
//! Session ids are credentials of a sort, so diagnostics carry only their
//! digest ([`handle_digest`]).

use std::path::PathBuf;

use cosmos_llm::{ContentBlock, Message, Role};
use cosmos_llm_tool::AgentEvent;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::sync::mpsc;

use crate::detect::Detected;
use crate::launch::{plan, Turn};
use crate::run::{run_invocation, steered, BackendError, RunOptions, RunOutcome};
use crate::spec::{BackendSpec, ResumeMode, StreamFormat};

/// What is stored after a turn on a backend, one per (conversation,
/// backend), to continue its session next turn.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::resume::ResumeRecord;
///
/// let r = ResumeRecord::new("claude", "sess-1", "/work").model("sonnet").last_message_id(4);
/// assert_eq!(r.last_message_id, Some(4));
/// assert!(r.handle_digest().starts_with("sha256:"));
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ResumeRecord {
    /// The backend's id.
    pub backend: String,
    /// The backend's own session id.
    pub session_id: String,
    /// The model the session ran with; `None` for the backend's default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// The working directory it ran in.
    pub cwd: PathBuf,
    /// The id of the last message of the conversation the session has
    /// seen (normally the reply to its last turn). Without it the session
    /// cannot be matched to the conversation, and is not resumed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_message_id: Option<u64>,
    /// The digest of the stable prompt prefix the session was given.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stable_prompt_hash: Option<String>,
    /// Input tokens of the session's last model call, for budgeting.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_input_tokens: Option<u64>,
}

impl ResumeRecord {
    /// A record with no model, cursor, digest or token count.
    pub fn new(
        backend: impl Into<String>,
        session_id: impl Into<String>,
        cwd: impl Into<PathBuf>,
    ) -> Self {
        Self {
            backend: backend.into(),
            session_id: session_id.into(),
            model: None,
            cwd: cwd.into(),
            last_message_id: None,
            stable_prompt_hash: None,
            last_input_tokens: None,
        }
    }

    /// Sets the model.
    #[must_use]
    pub fn model(mut self, m: impl Into<String>) -> Self {
        self.model = Some(m.into());
        self
    }

    /// Sets the cursor: the last message id the session has seen.
    #[must_use]
    pub fn last_message_id(mut self, id: u64) -> Self {
        self.last_message_id = Some(id);
        self
    }

    /// Sets the stable prompt digest.
    #[must_use]
    pub fn stable_prompt_hash(mut self, h: impl Into<String>) -> Self {
        self.stable_prompt_hash = Some(h.into());
        self
    }

    /// The session id's digest, for logs.
    pub fn handle_digest(&self) -> String {
        handle_digest(&self.session_id)
    }
}

/// The conversation as it is now, to compare with a [`ResumeRecord`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ResumeState {
    /// The backend about to run.
    pub backend: String,
    /// The model it will run with; `None` for its default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// The working directory.
    pub cwd: PathBuf,
    /// The id of the last message in the conversation, before the new one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_message_id: Option<u64>,
    /// The stable prompt prefix's digest now.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stable_prompt_hash: Option<String>,
}

impl ResumeState {
    /// A state with no model, cursor or digest.
    pub fn new(backend: impl Into<String>, cwd: impl Into<PathBuf>) -> Self {
        Self {
            backend: backend.into(),
            model: None,
            cwd: cwd.into(),
            last_message_id: None,
            stable_prompt_hash: None,
        }
    }

    /// Sets the model.
    #[must_use]
    pub fn model(mut self, m: impl Into<String>) -> Self {
        self.model = Some(m.into());
        self
    }

    /// Sets the cursor.
    #[must_use]
    pub fn last_message_id(mut self, id: u64) -> Self {
        self.last_message_id = Some(id);
        self
    }

    /// Sets the stable prompt digest.
    #[must_use]
    pub fn stable_prompt_hash(mut self, h: impl Into<String>) -> Self {
        self.stable_prompt_hash = Some(h.into());
        self
    }
}

/// Why a stored session is not continued.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Invalidation {
    /// Nothing is stored for this backend.
    NoRecord,
    /// The backend keeps no session we can continue.
    Unsupported,
    /// The record belongs to another backend.
    BackendChanged,
    /// The model differs from the session's.
    ModelChanged,
    /// The working directory differs from the session's.
    CwdChanged,
    /// The record has no message cursor.
    MissingCursor,
    /// The conversation moved on without this session: another backend
    /// ran in between, or a message was edited or removed.
    ConversationAdvanced,
    /// The backend refused to continue the session.
    ResumeRejected,
}

impl Invalidation {
    /// The snake_case code, as in `AgentEvent::SessionReseeded`.
    pub fn code(self) -> &'static str {
        match self {
            Self::NoRecord => "no_record",
            Self::Unsupported => "unsupported",
            Self::BackendChanged => "backend_changed",
            Self::ModelChanged => "model_changed",
            Self::CwdChanged => "cwd_changed",
            Self::MissingCursor => "missing_cursor",
            Self::ConversationAdvanced => "conversation_advanced",
            Self::ResumeRejected => "resume_rejected",
        }
    }

    /// Whether this abandons a stored session, as opposed to there being
    /// none to continue.
    pub fn abandons_session(self) -> bool {
        !matches!(self, Self::NoRecord | Self::Unsupported)
    }
}

/// What [`ResumeGuard::evaluate`] decided.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ResumeVerdict {
    /// The stored session matches; continue it.
    Resume,
    /// Start a new session with the full transcript.
    Fresh {
        /// Every check that failed, in a fixed order.
        reasons: Vec<Invalidation>,
    },
}

impl ResumeVerdict {
    /// The reasons for a fresh start; empty for `Resume`.
    pub fn reasons(&self) -> &[Invalidation] {
        match self {
            Self::Resume => &[],
            Self::Fresh { reasons } => reasons,
        }
    }
}

/// Decides whether a stored session may be continued.
#[derive(Debug, Clone, Copy, Default)]
#[non_exhaustive]
pub struct ResumeGuard;

/// `None`, `""` and `"default"` all mean the backend's default model.
fn model_key(m: Option<&str>) -> Option<&str> {
    m.filter(|m| !m.is_empty() && *m != "default")
}

impl ResumeGuard {
    /// Compares the stored record with the conversation now. Every failed
    /// check is reported, so diagnostics show all of them.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm_backend::resume::{Invalidation, ResumeGuard, ResumeRecord, ResumeState, ResumeVerdict};
    ///
    /// let stored = ResumeRecord::new("claude", "s1", "/w").model("sonnet").last_message_id(2);
    /// let now = ResumeState::new("claude", "/w").model("sonnet").last_message_id(2);
    /// assert_eq!(ResumeGuard::evaluate(Some(&stored), &now), ResumeVerdict::Resume);
    ///
    /// let now = now.model("opus");
    /// assert_eq!(
    ///     ResumeGuard::evaluate(Some(&stored), &now),
    ///     ResumeVerdict::Fresh { reasons: vec![Invalidation::ModelChanged] }
    /// );
    /// ```
    pub fn evaluate(record: Option<&ResumeRecord>, current: &ResumeState) -> ResumeVerdict {
        let Some(r) = record else {
            return ResumeVerdict::Fresh {
                reasons: vec![Invalidation::NoRecord],
            };
        };
        let mut reasons = Vec::new();
        if r.backend != current.backend {
            reasons.push(Invalidation::BackendChanged);
        }
        if model_key(r.model.as_deref()) != model_key(current.model.as_deref()) {
            reasons.push(Invalidation::ModelChanged);
        }
        if r.cwd != current.cwd {
            reasons.push(Invalidation::CwdChanged);
        }
        match (r.last_message_id, current.last_message_id) {
            (None, _) => reasons.push(Invalidation::MissingCursor),
            (Some(a), Some(b)) if a == b => {}
            (Some(_), _) => reasons.push(Invalidation::ConversationAdvanced),
        }
        if reasons.is_empty() {
            ResumeVerdict::Resume
        } else {
            ResumeVerdict::Fresh { reasons }
        }
    }

    /// Whether the stable prefix must be sent: always for a fresh session,
    /// and for a resumed one only when its digest changed (or either digest
    /// is unknown).
    pub fn include_stable(
        record: Option<&ResumeRecord>,
        current: &ResumeState,
        verdict: &ResumeVerdict,
    ) -> bool {
        match (verdict, record) {
            (ResumeVerdict::Resume, Some(r)) => {
                r.stable_prompt_hash.is_none()
                    || current.stable_prompt_hash.is_none()
                    || r.stable_prompt_hash != current.stable_prompt_hash
            }
            _ => true,
        }
    }
}

/// How a resume rejection was recognized.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RejectionSignal {
    /// The backend's own structured signal: Claude Code's error `result`
    /// with no turns and no API time, or an ACP agent that could not load
    /// the session.
    Structured,
    /// An `Error` event matched one of the spec's `rejected_patterns`.
    Text {
        /// The pattern that matched.
        pattern: String,
    },
}

/// Recognizes a backend refusing to continue a session.
#[derive(Debug, Clone, Copy, Default)]
#[non_exhaustive]
pub struct ResumeFailure;

impl ResumeFailure {
    /// Whether a run that tried to resume (`attempted`) was rejected.
    ///
    /// A turn that did not try to resume is never a rejection, whatever its
    /// text says. Nor is one that produced output: a rejected resume fails
    /// before any model call. The structured signal on `outcome` wins; the
    /// spec's `rejected_patterns` are matched, case-insensitively, only
    /// against `Error` events.
    pub fn detect(
        spec: &BackendSpec,
        attempted: bool,
        outcome: &RunOutcome,
        events: &[AgentEvent],
    ) -> Option<RejectionSignal> {
        if !attempted || outcome.interrupted {
            return None;
        }
        if outcome.resume_rejected || outcome.resumed == Some(false) {
            return Some(RejectionSignal::Structured);
        }
        if events.iter().any(is_progress) {
            return None;
        }
        events.iter().find_map(|e| match e {
            AgentEvent::Error { message, .. } => {
                let lower = message.to_lowercase();
                spec.resume
                    .rejected_patterns
                    .iter()
                    .find(|p| !p.is_empty() && lower.contains(&p.to_lowercase()))
                    .map(|p| RejectionSignal::Text { pattern: p.clone() })
            }
            _ => None,
        })
    }
}

/// Whether an event shows the model ran: anything but turn bookkeeping,
/// usage, errors and debug frames. Unknown variants count, so an event this
/// crate does not know never hides output.
fn is_progress(e: &AgentEvent) -> bool {
    !matches!(
        e,
        AgentEvent::TurnStarted { .. }
            | AgentEvent::TurnFinished { .. }
            | AgentEvent::Usage { .. }
            | AgentEvent::Error { .. }
            | AgentEvent::Raw { .. }
            | AgentEvent::Timeline { .. }
            | AgentEvent::SessionReseeded { .. }
    )
}

/// `sha256:` and the first 16 hex digits of the id's SHA-256. Logs and
/// diagnostics carry this, never the id.
///
/// # Examples
///
/// ```
/// let d = cosmos_llm_backend::resume::handle_digest("sess-1");
/// assert_eq!(d.len(), "sha256:".len() + 16);
/// assert!(!d.contains("sess-1"));
/// ```
pub fn handle_digest(id: &str) -> String {
    let hash = Sha256::digest(id.as_bytes());
    let hex: String = hash.iter().take(8).map(|b| format!("{b:02x}")).collect();
    format!("sha256:{hex}")
}

/// The conversation a resumable turn belongs to: what a fresh session needs
/// to catch up.
///
/// `transcript` is the model's view of the conversation before the new
/// message (an agent-core `LoadedSession`'s thread history, for one), and
/// `last_message_id` the id of its last message.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Conversation {
    /// The messages so far, oldest first.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub transcript: Vec<Message>,
    /// The id of the last message in `transcript`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_message_id: Option<u64>,
    /// Instructions sent ahead of everything else: always to a fresh
    /// session, and to a resumed one when their digest changed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stable_prefix: Option<String>,
    /// The digest of `stable_prefix` (a `PlanDigest`'s `whole`, for one).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stable_prompt_hash: Option<String>,
}

impl Conversation {
    /// A conversation with these messages so far.
    pub fn new(transcript: Vec<Message>) -> Self {
        Self {
            transcript,
            ..Self::default()
        }
    }

    /// Sets the cursor.
    #[must_use]
    pub fn last_message_id(mut self, id: u64) -> Self {
        self.last_message_id = Some(id);
        self
    }

    /// Sets the stable prefix and its digest.
    #[must_use]
    pub fn stable_prefix(mut self, text: impl Into<String>, hash: impl Into<String>) -> Self {
        self.stable_prefix = Some(text.into());
        self.stable_prompt_hash = Some(hash.into());
        self
    }

    /// The state to check a stored record against, for `turn` on `backend`.
    pub fn state(&self, backend: &str, turn: &Turn) -> ResumeState {
        ResumeState {
            backend: backend.to_owned(),
            model: model_key(turn.model.as_deref()).map(str::to_owned),
            cwd: turn.cwd.clone(),
            last_message_id: self.last_message_id,
            stable_prompt_hash: self.stable_prompt_hash.clone(),
        }
    }
}

/// Short messages that mean "carry on". Compared after lowercasing and
/// trimming whitespace and trailing punctuation.
pub const CONTINUATION_DIRECTIVES: &[&str] = &[
    "continue",
    "please continue",
    "continue please",
    "keep going",
    "go on",
    "carry on",
    "proceed",
    "resume",
    "go ahead",
    "continue where you left off",
    "pick up where you left off",
];

/// Whether `text` is only a continuation directive.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::resume::is_continuation;
///
/// assert!(is_continuation("  Keep going! "));
/// assert!(!is_continuation("continue with the parser, then add tests"));
/// ```
pub fn is_continuation(text: &str) -> bool {
    let t = text
        .trim()
        .trim_end_matches(|c: char| c.is_ascii_punctuation() || c.is_whitespace())
        .to_lowercase();
    CONTINUATION_DIRECTIVES.contains(&t.as_str())
}

/// The last thing the user really asked: the last user message that is not
/// a tool result, empty, or a continuation directive.
pub fn last_real_request(transcript: &[Message]) -> Option<String> {
    transcript.iter().rev().find_map(|m| {
        if m.role != Role::User || m.is_tool_result() {
            return None;
        }
        let t = m.text();
        (!t.trim().is_empty() && !is_continuation(&t)).then_some(t)
    })
}

/// A prompt built for a resumed or a fresh session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ReseedPrompt {
    /// The text to send.
    pub text: String,
    /// The stable prefix is in it.
    pub stable_sent: bool,
    /// The transcript is in it.
    pub transcript_sent: bool,
    /// The new message was a continuation directive, replaced by the last
    /// real request.
    pub continuation_expanded: bool,
}

const TRANSCRIPT_INTRO: &str = "This conversation began in an earlier session that cannot be \
continued. The transcript so far is below; carry on from where it ends.";

/// Builds the prompt for a turn.
///
/// With `transcript` set and a non-empty transcript, the conversation is
/// rendered ahead of the new message, and a new message that is only a
/// continuation directive ("continue", "keep going") is replaced by the
/// last real request, so it does not land in a session that never saw what
/// it refers to.
///
/// # Examples
///
/// ```
/// use cosmos_llm::Message;
/// use cosmos_llm_backend::resume::{reseed_prompt, Conversation};
///
/// let c = Conversation::new(vec![Message::user("port the lexer"), Message::assistant("Half done.")]);
/// let p = reseed_prompt(&c, "continue", false, true);
/// assert!(p.continuation_expanded);
/// assert!(p.text.contains("<message role=\"assistant\">\nHalf done.\n</message>"));
/// assert!(p.text.ends_with("port the lexer"));
///
/// // Resuming: just the new message.
/// assert_eq!(reseed_prompt(&c, "continue", false, false).text, "continue");
/// ```
pub fn reseed_prompt(
    conversation: &Conversation,
    prompt: &str,
    stable: bool,
    transcript: bool,
) -> ReseedPrompt {
    let mut parts: Vec<String> = Vec::new();
    let stable_sent = match (&conversation.stable_prefix, stable) {
        (Some(prefix), true) if !prefix.trim().is_empty() => {
            parts.push(prefix.trim_end().to_owned());
            true
        }
        _ => false,
    };
    let transcript_sent = transcript && !conversation.transcript.is_empty();
    let mut message = prompt.to_owned();
    let mut continuation_expanded = false;
    if transcript_sent {
        parts.push(format!(
            "{TRANSCRIPT_INTRO}\n\n{}",
            render_transcript(&conversation.transcript)
        ));
        if is_continuation(prompt) {
            if let Some(request) = last_real_request(&conversation.transcript) {
                message = format!(
                    "Continue working on this request, picking up where the transcript \
                     leaves off:\n\n{request}"
                );
                continuation_expanded = true;
            }
        }
    }
    parts.push(message);
    ReseedPrompt {
        text: parts.join("\n\n"),
        stable_sent,
        transcript_sent,
        continuation_expanded,
    }
}

/// Renders messages as tagged text for a session that never saw them.
/// Reasoning is left out; tool calls and results are summarized inline.
pub fn render_transcript(messages: &[Message]) -> String {
    let mut out = String::from("<transcript>\n");
    for m in messages {
        let role = match m.role {
            Role::System => "system",
            Role::User if m.is_tool_result() => "tool",
            Role::User => "user",
            Role::Assistant => "assistant",
            _ => "tool",
        };
        let body: Vec<String> = m.content.iter().filter_map(render_block).collect();
        if body.is_empty() {
            continue;
        }
        out.push_str(&format!(
            "<message role=\"{role}\">\n{}\n</message>\n",
            body.join("\n")
        ));
    }
    out.push_str("</transcript>");
    out
}

fn render_block(b: &ContentBlock) -> Option<String> {
    match b {
        ContentBlock::Text { text } if !text.trim().is_empty() => Some(text.clone()),
        ContentBlock::Image { .. } => Some("[image]".to_owned()),
        ContentBlock::ToolUse { name, input, .. } => Some(format!("[tool call {name}: {input}]")),
        ContentBlock::ToolResult {
            content, is_error, ..
        } => {
            let text: Vec<String> = content.iter().filter_map(render_block).collect();
            let label = if *is_error {
                "tool error"
            } else {
                "tool result"
            };
            Some(format!("[{label}: {}]", text.join("\n")))
        }
        _ => None,
    }
}

/// What [`run_resumable`] did about the stored session. Carries the
/// handle's digest, never the handle.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ResumeReport {
    /// The guard's decision before running.
    pub verdict: ResumeVerdict,
    /// The stored session's [`handle_digest`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    /// A resume was attempted.
    pub attempted: bool,
    /// How the backend's rejection was recognized, if it rejected.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rejection: Option<RejectionSignal>,
    /// A stored session was abandoned and the turn ran fresh with the
    /// transcript (`resume_auto_reseeded`).
    pub auto_reseeded: bool,
    /// The transcript was sent.
    pub transcript_sent: bool,
    /// The stable prefix was sent.
    pub stable_sent: bool,
    /// A continuation directive was replaced by the last real request.
    pub continuation_expanded: bool,
    /// Processes started: 2 when a CLI's rejected resume was re-run.
    pub runs: u32,
}

/// What [`run_resumable`] returns.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct ResumeRun {
    /// The run that counts (the re-run, after a rejection).
    pub outcome: RunOutcome,
    /// What happened to the stored session.
    pub report: ResumeReport,
    /// What to store for next turn, or `None` to clear the record (the
    /// backend gave no session id). Its `last_message_id` is unset: set it
    /// with [`ResumeRecord::last_message_id`] to the id of the last message
    /// stored for this turn, or the next turn will start fresh.
    pub record: Option<ResumeRecord>,
}

/// Runs a turn that continues `record`'s session when [`ResumeGuard`]
/// allows it, and reseeds a new one with the conversation when it does not
/// or when the backend rejects the resume. See the [module docs](self).
///
/// `turn.prompt` is the new message; `turn.resume_session_id` is ignored,
/// since the guard decides. Events go to `events` as in [`crate::run()`],
/// except that a CLI's resumed attempt is held back until it shows output,
/// so a rejected attempt never reaches the caller.
///
/// # Errors
///
/// As for [`crate::run()`].
pub async fn run_resumable(
    spec: &BackendSpec,
    detected: &Detected,
    turn: &Turn,
    conversation: &Conversation,
    record: Option<&ResumeRecord>,
    options: RunOptions,
    events: mpsc::Sender<AgentEvent>,
) -> Result<ResumeRun, BackendError> {
    let state = conversation.state(&spec.id, turn);
    let verdict = if spec.resume.mode == ResumeMode::None {
        ResumeVerdict::Fresh {
            reasons: vec![Invalidation::Unsupported],
        }
    } else {
        ResumeGuard::evaluate(record, &state)
    };
    let include_stable = ResumeGuard::include_stable(record, &state, &verdict);
    let mut report = ResumeReport {
        verdict: verdict.clone(),
        handle: record.map(ResumeRecord::handle_digest),
        attempted: false,
        rejection: None,
        auto_reseeded: false,
        transcript_sent: false,
        stable_sent: false,
        continuation_expanded: false,
        runs: 0,
    };
    let fresh = reseed_prompt(conversation, &turn.prompt, true, true);

    let resume_id = match (&verdict, record) {
        (ResumeVerdict::Resume, Some(r)) => Some(r.session_id.clone()),
        _ => None,
    };
    let (outcome, tap) = if let Some(id) = resume_id {
        report.attempted = true;
        let resumed = reseed_prompt(conversation, &turn.prompt, include_stable, false);
        let mut t = steered(turn, &options);
        t.prompt.clone_from(&resumed.text);
        t.resume_session_id = Some(id);
        let mut inv = plan(spec, detected, &t, &options.plan)?;
        let acp = spec.stream_format.is_protocol();
        if let Some(p) = inv.protocol.as_mut() {
            p.fallback_prompt = Some(fresh.text.clone());
        }
        report.runs = 1;
        let (outcome, mut tap) =
            tapped(&inv, spec.stream_format, options.clone(), &events, !acp).await?;
        let rejection = ResumeFailure::detect(spec, true, &outcome, &tap.seen);
        report.rejection.clone_from(&rejection);
        match rejection {
            // The protocol driver (ACP, Codex app-server, pi) already sent
            // the fallback prompt to a new session, and said so on the
            // stream.
            Some(_) if acp => {
                report.auto_reseeded = true;
                set_sent(&mut report, &fresh);
                (outcome, tap)
            }
            Some(_) => {
                let _ = events
                    .send(AgentEvent::SessionReseeded {
                        backend: spec.id.clone(),
                        reasons: vec![Invalidation::ResumeRejected.code().to_owned()],
                    })
                    .await;
                report.auto_reseeded = true;
                report.runs = 2;
                set_sent(&mut report, &fresh);
                let inv = fresh_invocation(spec, detected, turn, &fresh.text, &options)?;
                tapped(&inv, spec.stream_format, options, &events, false).await?
            }
            None => {
                tap.flush(&events).await;
                set_sent(&mut report, &resumed);
                (outcome, tap)
            }
        }
    } else {
        let abandoned: Vec<String> = verdict
            .reasons()
            .iter()
            .filter(|r| r.abandons_session())
            .map(|r| r.code().to_owned())
            .collect();
        if !abandoned.is_empty() {
            report.auto_reseeded = true;
            let _ = events
                .send(AgentEvent::SessionReseeded {
                    backend: spec.id.clone(),
                    reasons: abandoned,
                })
                .await;
        }
        set_sent(&mut report, &fresh);
        report.runs = 1;
        let inv = fresh_invocation(spec, detected, turn, &fresh.text, &options)?;
        tapped(&inv, spec.stream_format, options, &events, false).await?
    };

    let record = outcome
        .session_id
        .clone()
        .or_else(|| turn.new_session_id.clone())
        .map(|sid| ResumeRecord {
            backend: spec.id.clone(),
            session_id: sid,
            model: state.model.clone(),
            cwd: turn.cwd.clone(),
            last_message_id: None,
            stable_prompt_hash: conversation.stable_prompt_hash.clone(),
            last_input_tokens: tap.last_input_tokens,
        });
    Ok(ResumeRun {
        outcome,
        report,
        record,
    })
}

fn set_sent(report: &mut ResumeReport, p: &ReseedPrompt) {
    report.transcript_sent = p.transcript_sent;
    report.stable_sent = p.stable_sent;
    report.continuation_expanded = p.continuation_expanded;
}

fn fresh_invocation(
    spec: &BackendSpec,
    detected: &Detected,
    turn: &Turn,
    prompt: &str,
    options: &RunOptions,
) -> Result<crate::launch::Invocation, BackendError> {
    let mut t = steered(turn, options);
    t.prompt = prompt.to_owned();
    t.resume_session_id = None;
    Ok(plan(spec, detected, &t, &options.plan)?)
}

/// What passed through a run's event stream.
#[derive(Debug, Default)]
struct Tap {
    /// Every event, for [`ResumeFailure::detect`].
    seen: Vec<AgentEvent>,
    /// Events not yet forwarded (held until the run showed progress).
    held: Vec<AgentEvent>,
    last_input_tokens: Option<u64>,
}

impl Tap {
    async fn flush(&mut self, events: &mpsc::Sender<AgentEvent>) {
        for e in std::mem::take(&mut self.held) {
            let _ = events.send(e).await;
        }
    }
}

/// Runs an invocation, passing its events on. With `hold`, events are held
/// back until one shows progress, so a rejected resume can be dropped.
async fn tapped(
    inv: &crate::launch::Invocation,
    format: StreamFormat,
    options: RunOptions,
    events: &mpsc::Sender<AgentEvent>,
    hold: bool,
) -> Result<(RunOutcome, Tap), BackendError> {
    let (tx, mut rx) = mpsc::channel(64);
    let forward = async {
        let mut tap = Tap::default();
        let mut holding = hold;
        while let Some(e) = rx.recv().await {
            if let AgentEvent::Usage { turn, .. } = &e {
                tap.last_input_tokens = Some(turn.prompt_tokens);
            }
            tap.seen.push(e.clone());
            if holding && is_progress(&e) {
                holding = false;
                tap.flush(events).await;
            }
            if holding {
                tap.held.push(e);
            } else {
                let _ = events.send(e).await;
            }
        }
        tap
    };
    let (outcome, tap) = tokio::join!(run_invocation(inv, format, options, tx), forward);
    Ok((outcome?, tap))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stored() -> ResumeRecord {
        ResumeRecord::new("claude", "s1", "/w")
            .model("sonnet")
            .last_message_id(4)
            .stable_prompt_hash("aa")
    }

    fn now() -> ResumeState {
        ResumeState::new("claude", "/w")
            .model("sonnet")
            .last_message_id(4)
            .stable_prompt_hash("aa")
    }

    #[test]
    fn a_matching_record_resumes_without_the_stable_prefix() {
        let v = ResumeGuard::evaluate(Some(&stored()), &now());
        assert_eq!(v, ResumeVerdict::Resume);
        assert!(!ResumeGuard::include_stable(Some(&stored()), &now(), &v));
        let changed = now().stable_prompt_hash("bb");
        assert!(ResumeGuard::include_stable(Some(&stored()), &changed, &v));
    }

    #[test]
    fn every_failed_check_is_reported() {
        let mut s = ResumeState::new("codex", "/elsewhere").last_message_id(9);
        s.model = None;
        let ResumeVerdict::Fresh { reasons } = ResumeGuard::evaluate(Some(&stored()), &s) else {
            panic!("resumed");
        };
        assert_eq!(
            reasons,
            [
                Invalidation::BackendChanged,
                Invalidation::ModelChanged,
                Invalidation::CwdChanged,
                Invalidation::ConversationAdvanced
            ]
        );
        let mut r = stored();
        r.last_message_id = None;
        assert_eq!(
            ResumeGuard::evaluate(Some(&r), &now()).reasons(),
            [Invalidation::MissingCursor]
        );
        assert_eq!(
            ResumeGuard::evaluate(None, &now()).reasons(),
            [Invalidation::NoRecord]
        );
    }

    #[test]
    fn default_model_spellings_are_the_same_model() {
        let mut r = stored();
        r.model = Some("default".into());
        let mut s = now();
        s.model = None;
        assert_eq!(ResumeGuard::evaluate(Some(&r), &s), ResumeVerdict::Resume);
    }

    #[test]
    fn a_fresh_prompt_carries_the_stable_prefix_and_transcript() {
        let c = Conversation::new(vec![
            Message::user("rename foo"),
            Message::assistant("Done."),
            Message::user("keep going"),
            Message::assistant("All renamed."),
        ])
        .stable_prefix("You are careful.", "aa");
        let p = reseed_prompt(&c, "now run the tests", true, true);
        assert!(p.stable_sent && p.transcript_sent && !p.continuation_expanded);
        assert!(p.text.starts_with("You are careful.\n\n"));
        assert!(p
            .text
            .contains("<message role=\"user\">\nrename foo\n</message>"));
        assert!(p.text.ends_with("</transcript>\n\nnow run the tests"));

        // A directive expands to the last real request, not the last
        // directive.
        let p = reseed_prompt(&c, "Continue.", false, true);
        assert!(p.continuation_expanded && !p.stable_sent);
        assert!(p.text.ends_with("\n\nrename foo"));
    }

    #[test]
    fn handle_digests_are_stable_and_hide_the_id() {
        assert_eq!(handle_digest("abc"), handle_digest("abc"));
        assert_ne!(handle_digest("abc"), handle_digest("abd"));
        assert_eq!(handle_digest("abc"), "sha256:ba7816bf8f01cfea");
    }

    #[test]
    fn text_fallback_needs_an_attempt_and_no_output() {
        let reg = crate::Registry::builtin();
        let spec = reg.get("codex").unwrap();
        let outcome = RunOutcome {
            exit: crate::ExitInfo {
                code: Some(1),
                signal: None,
                stderr_tail: String::new(),
            },
            session_id: None,
            completed: false,
            failed: true,
            interrupted: false,
            resumed: None,
            resume_rejected: false,
            #[cfg(feature = "acp")]
            approvals: Vec::new(),
        };
        let err = AgentEvent::Error {
            message: "codex exited with code 1: Error: No rollout found for thread ID t1".into(),
            retryable: false,
        };
        assert_eq!(
            ResumeFailure::detect(spec, true, &outcome, std::slice::from_ref(&err)),
            Some(RejectionSignal::Text {
                pattern: "no rollout found for thread id".into()
            })
        );
        assert_eq!(
            ResumeFailure::detect(spec, false, &outcome, std::slice::from_ref(&err)),
            None
        );
        let said = AgentEvent::TextDelta { text: "hm".into() };
        assert_eq!(
            ResumeFailure::detect(spec, true, &outcome, &[said, err]),
            None
        );
    }
}
