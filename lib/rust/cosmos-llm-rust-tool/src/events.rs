//! The loop's output IRs: what a run tells its frontend, and what a tool
//! call produced (005).
//!
//! Everything here is owned, serializable data. The core, the session log and
//! every frontend consume these without depending on loop internals. On the
//! wire each enum is a `type`-tagged, `snake_case` object.

use cosmos_llm::{ContentBlock, Marker, StreamWarning};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::agent::TokenUsage;
use crate::approval::{ApprovalRequest, Decision};
use crate::completion::RunVerdict;
use crate::deadline::DeadlineHit;
use crate::human_input::{HumanInputRequest, HumanInputResponse, InputError};
use crate::loop_guard::LoopDetection;
use crate::run_retry::RetryDecision;
use crate::timeline::RunTimeline;

/// Text shown to the model for a call that was cut short by an interrupt.
pub const INTERRUPTED_TEXT: &str = "Interrupted by user";

/// Text shown to the model for a call that a run deadline cut short.
pub const TIMED_OUT_TEXT: &str =
    "Stopped: the run's time limit passed before this call finished. It may or may not have \
taken effect.";

/// What a tool call produced.
///
/// `content` is what the model sees; `display` is for the UI only. An edit
/// tool returns a short confirmation in `content` and a structured diff in
/// `display`. Each tool crate documents the IR it puts in `display`
/// (`FileDiff` for edits, a shell-run record for bash), so frontends
/// deserialize a known type instead of probing JSON.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::ToolOutcome;
///
/// let ok = ToolOutcome::text("wrote 3 lines");
/// assert_eq!(ok.as_text(), "wrote 3 lines");
/// assert!(!ok.is_error);
///
/// let bad = ToolOutcome::error("no such file");
/// assert!(bad.is_error);
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ToolOutcome {
    /// What the model sees.
    pub content: Vec<ContentBlock>,
    /// The call failed; the model should treat `content` as an error.
    #[serde(default)]
    pub is_error: bool,
    /// Richer data for the UI: a diff, an exit code, ...
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display: Option<Value>,
    /// The output limit cut the result.
    #[serde(default, skip_serializing_if = "is_false")]
    pub truncated: bool,
    /// Where the full text was kept when it was cut and a spill store is set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spill_path: Option<String>,
}

fn is_false(b: &bool) -> bool {
    !*b
}

impl ToolOutcome {
    /// A successful, text-only outcome.
    pub fn text(text: impl Into<String>) -> Self {
        Self {
            content: vec![ContentBlock::text(text)],
            is_error: false,
            display: None,
            truncated: false,
            spill_path: None,
        }
    }

    /// A failed, text-only outcome.
    pub fn error(text: impl Into<String>) -> Self {
        Self {
            is_error: true,
            ..Self::text(text)
        }
    }

    /// The outcome for a call the user interrupted.
    pub fn interrupted() -> Self {
        Self::error(INTERRUPTED_TEXT)
    }

    /// Attaches UI-only data.
    #[must_use]
    pub fn with_display(mut self, display: Value) -> Self {
        self.display = Some(display);
        self
    }

    /// Whether the call failed, for progress tracking: an error, or a
    /// `display` object whose integer `exit_code` is not zero.
    ///
    /// A shell tool reports a non-zero exit as a normal result the model can
    /// read, not an error, but a failing `cargo test` run eight times is still
    /// eight failures.
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_tool::ToolOutcome;
    /// use serde_json::json;
    ///
    /// assert!(ToolOutcome::error("boom").failed());
    /// assert!(ToolOutcome::text("[exit code: 1]").with_display(json!({"exit_code": 1})).failed());
    /// assert!(!ToolOutcome::text("ok").with_display(json!({"exit_code": 0})).failed());
    /// ```
    pub fn failed(&self) -> bool {
        self.is_error
            || self
                .display
                .as_ref()
                .and_then(|d| d.get("exit_code"))
                .and_then(Value::as_i64)
                .is_some_and(|code| code != 0)
    }

    /// The text blocks of `content`, concatenated.
    pub fn as_text(&self) -> String {
        self.content
            .iter()
            .filter_map(|b| match b {
                ContentBlock::Text { text } => Some(text.as_str()),
                _ => None,
            })
            .collect()
    }
}

/// Why a turn (one model call and the tools it asked for) ended.
///
/// The last `TurnFinished` of a run carries the reason the run ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TurnStop {
    /// Tools ran; the loop continues with another turn.
    ToolUse,
    /// The model stopped calling tools.
    EndTurn,
    /// A tool called `Session::finish`.
    Finished,
    /// `max_steps` was reached.
    Steps,
    /// The budget callback stopped the run.
    Budget,
    /// An approval returned `Abort`.
    Aborted,
    /// The cancellation token fired.
    Interrupted,
    /// The loop guard halted a run that was repeating failing calls.
    LoopDetected,
    /// A stream filter rejected the model's output, such as a fabricated
    /// `## user` line; see [`AgentEvent::StreamWarning`].
    OutputRejected,
    /// A run deadline passed; see [`AgentEvent::DeadlineReached`].
    TimedOut,
}

/// One thing that happened during a run, in order.
///
/// Sent on a bounded `tokio::sync::mpsc` channel: when the receiver falls
/// behind, the loop waits, which is the right backpressure for a UI. A dropped
/// receiver is ignored and the run continues.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::AgentEvent;
///
/// let e = AgentEvent::TextDelta { text: "hi".into() };
/// assert_eq!(serde_json::to_value(&e).unwrap()["type"], "text_delta");
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AgentEvent {
    /// A model call is about to start. `turn` counts from 1 within a run.
    TurnStarted {
        /// The turn number.
        turn: u32,
    },
    /// A fragment of the model's text.
    TextDelta {
        /// The fragment.
        text: String,
    },
    /// A fragment of the model's reasoning.
    ThinkingDelta {
        /// The fragment.
        text: String,
    },
    /// How many reasoning tokens the current thinking block has used so far.
    /// Cumulative within the block, so the last value wins; a new block
    /// starts again from a small number. Sent by backends that bill for
    /// reasoning without showing it.
    ThinkingTokens {
        /// Tokens so far in this block.
        tokens: u64,
    },
    /// The model has started a tool call; arguments are still streaming.
    ToolCallStarted {
        /// The model's id for the call.
        call_id: String,
        /// The tool's name.
        name: String,
        /// Who runs the call. Omitted on the wire for [`ToolOrigin::Native`].
        #[serde(default, skip_serializing_if = "ToolOrigin::is_native")]
        origin: ToolOrigin,
    },
    /// Raw partial JSON, for UIs that preview e.g. the file being written.
    ToolCallArgsDelta {
        /// The call this belongs to.
        call_id: String,
        /// The fragment.
        delta: String,
    },
    /// Arguments complete; about to ask for approval or execute.
    ToolCallReady {
        /// The model's id for the call.
        call_id: String,
        /// The tool's name.
        name: String,
        /// The parsed arguments.
        input: Value,
        /// Who runs the call. Omitted on the wire for [`ToolOrigin::Native`].
        #[serde(default, skip_serializing_if = "ToolOrigin::is_native")]
        origin: ToolOrigin,
    },
    /// A tool call's target file is known while its arguments still stream:
    /// the `file_path` of a write, as soon as its closing quote arrives.
    /// At most one per call, and never a partial path. See
    /// [`PartialArgsFieldExtractor`](crate::partial_args::PartialArgsFieldExtractor).
    ToolCallTarget {
        /// The call.
        call_id: String,
        /// The file it will write.
        path: String,
    },
    /// A foreign agent is already running a call whose arguments it has not
    /// reported yet. A `ToolCallReady` with the same id follows once they
    /// are known, then `ToolFinished`; no `ToolStarted` is sent for it.
    ToolInFlight {
        /// The call.
        call_id: String,
        /// The tool's name.
        name: String,
        /// Who runs the call.
        #[serde(default, skip_serializing_if = "ToolOrigin::is_native")]
        origin: ToolOrigin,
    },
    /// The approver is being asked. The frontend should show the prompt.
    ApprovalRequested {
        /// What is being asked.
        request: ApprovalRequest,
    },
    /// The approver answered (or the user interrupted, which reads as abort).
    ApprovalResolved {
        /// The call that was decided.
        call_id: String,
        /// The answer.
        decision: Decision,
    },
    /// A person is being asked a typed question (the `ask_user` tool, or a
    /// host using [`HumanInputGate`](crate::human_input::HumanInputGate)).
    /// Not sent when the answer came from the cache. Answered by
    /// `InputResolved` or `InputFailed` with the same id.
    InputRequested {
        /// The question.
        request: HumanInputRequest,
    },
    /// A question has its answer: from the person, the cache, a default, or
    /// the timeout policy.
    InputResolved {
        /// The request's id.
        request_id: String,
        /// The answer.
        response: HumanInputResponse,
    },
    /// A question got no usable answer; the prompt can be closed.
    InputFailed {
        /// The request's id.
        request_id: String,
        /// Why.
        error: InputError,
    },
    /// The call passed approval and is executing.
    ToolStarted {
        /// The call.
        call_id: String,
    },
    /// Progress from a long tool, such as shell output lines.
    ToolOutputDelta {
        /// The call.
        call_id: String,
        /// The chunk.
        chunk: String,
    },
    /// The call has a result (including denials, errors and interruptions).
    ToolFinished {
        /// The call.
        call_id: String,
        /// What it produced.
        result: ToolOutcome,
    },
    /// Queued user input was delivered into the history at a safe point.
    InputDelivered {
        /// The delivered text.
        text: String,
    },
    /// Usage for the turn that just ended, and the run so far.
    Usage {
        /// This turn only.
        turn: TokenUsage,
        /// The run so far.
        total: TokenUsage,
    },
    /// The loop guard saw calls failing without progress and told the model
    /// to change approach.
    LoopWarned {
        /// What was seen.
        detection: LoopDetection,
    },
    /// The loop guard ended the run; a `TurnFinished` with
    /// [`TurnStop::LoopDetected`] follows.
    LoopHalted {
        /// What was seen.
        detection: LoopDetection,
    },
    /// A stream filter found a problem in the model's output and removed
    /// the offending text before it was shown. With the default
    /// [`RoleGuard::Abort`](crate::agent::RoleGuard::Abort), a
    /// `TurnFinished` with [`TurnStop::OutputRejected`] follows.
    StreamWarning {
        /// What was found.
        warning: StreamWarning,
    },
    /// A control marker the model wrote, stripped from the text deltas
    /// ([`AgentLoop::with_done_marker`](crate::AgentLoop::with_done_marker)).
    /// Sent after the text that preceded it.
    Marker {
        /// The marker.
        marker: Marker,
    },
    /// A run deadline passed ([`AgentLoop::with_deadlines`](crate::AgentLoop::with_deadlines)).
    /// The run stops like an interrupt; a `TurnFinished` with
    /// [`TurnStop::TimedOut`] follows.
    DeadlineReached {
        /// Which deadline.
        hit: DeadlineHit,
    },
    /// A turn ended.
    TurnFinished {
        /// The turn number.
        turn: u32,
        /// Why it ended.
        stop: TurnStop,
    },
    /// The run failed; the error is also returned from `run`.
    Error {
        /// A description.
        message: String,
        /// Whether trying again may succeed.
        retryable: bool,
    },
    /// A run driven by [`RunRetry`](crate::run_retry::RunRetry) failed, and
    /// this is what happens next. Follows the attempt's `Error`; a `retry`
    /// or `resume` is followed by a new attempt starting at turn 1.
    RetryDecided {
        /// The attempt that failed, counting from 1.
        attempt: u32,
        /// Retry, resume, or stop.
        decision: RetryDecision,
    },
    /// Whether the run finished its work and met its output contract. Sent
    /// once, before `Timeline`, on a run that returned `Ok`. The same value
    /// is on `RunOutcome::verdict`.
    RunVerdict {
        /// The verdict.
        verdict: RunVerdict,
    },
    /// The run's lifecycle marks and phases, sent once as it ends (after
    /// `Error` on a failed run). The same value is on `RunOutcome::timeline`.
    Timeline {
        /// The sealed timeline.
        timeline: RunTimeline,
    },
    /// A frame a foreign agent sent that no other event carries, passed
    /// through for debugging. Only sent when the caller asks for it; it may
    /// hold anything the agent printed, so never export it unredacted.
    Raw {
        /// Which backend sent it.
        source: String,
        /// The frame.
        value: Value,
    },
    /// A foreign agent's stored session was not continued, so this turn
    /// starts a new one seeded with the full transcript. Sent before the
    /// turn's first `TurnStarted`. When the backend rejected the resume, the
    /// rejected attempt's events are not sent.
    SessionReseeded {
        /// Which backend.
        backend: String,
        /// Why, as snake_case codes: `model_changed`, `cwd_changed`,
        /// `missing_cursor`, `conversation_advanced`, `backend_changed`,
        /// `resume_rejected`.
        reasons: Vec<String>,
    },
}

/// Who runs a tool call: our own loop, or a foreign agent we are driving.
///
/// Policies use it to tell a call they can still stop from one a backend
/// has already made or will make with its own authority.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::ToolOrigin;
///
/// let o = ToolOrigin::backend("codex", "command_execution");
/// assert_eq!(serde_json::to_value(&o).unwrap()["type"], "backend");
/// assert!(ToolOrigin::default().is_native());
/// ```
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ToolOrigin {
    /// Our own loop runs it, after approval.
    #[default]
    Native,
    /// A foreign agent CLI runs it.
    Backend {
        /// The backend's id (`claude`, `codex`, ...).
        id: String,
        /// The tool's name as the backend called it, before it was mapped
        /// onto ours.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tool: Option<String>,
    },
    /// A foreign agent asked for one of our tools through the MCP tool
    /// server we gave it (`cosmos-llm-backend`'s `mcp` module). We run it,
    /// after our own approval, as for [`ToolOrigin::Native`]; the backend's
    /// own stream also shows the call, under its MCP name.
    Served {
        /// The backend's id (`claude`, `codex`, ...).
        id: String,
    },
}

impl ToolOrigin {
    /// A call made by backend `id`, which named the tool `tool`.
    pub fn backend(id: impl Into<String>, tool: impl Into<String>) -> Self {
        Self::Backend {
            id: id.into(),
            tool: Some(tool.into()),
        }
    }

    /// A call backend `id` asked us to run through our MCP tool server.
    pub fn served(id: impl Into<String>) -> Self {
        Self::Served { id: id.into() }
    }

    /// Whether our own loop runs it.
    pub fn is_native(&self) -> bool {
        matches!(self, Self::Native)
    }
}
