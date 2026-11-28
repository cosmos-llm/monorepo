//! AG-UI encoding of the loop's event stream (-1135).
//!
//! [AG-UI](https://docs.ag-ui.com) is the event protocol CopilotKit and other
//! agent frontends read. [`AgUiEncoder`] lowers each [`AgentEvent`] into
//! zero or more [`AgUiFrame`]s: an [`AgUiEvent`] numbered with a per-run
//! `seq`. It sits beside the `jsonl` and `trongo` outputs of
//! [`exec`](crate::exec) (`--output ag-ui`).
//!
//! The encoder pins AG-UI spec [`AG_UI_PROTOCOL_VERSION`] and models every
//! event type that version defines, although it only emits some of them.
//!
//! # State
//!
//! AG-UI brackets content (`TEXT_MESSAGE_START` … `END`, `TOOL_CALL_START`
//! … `END`, `RUN_STARTED` … `RUN_FINISHED`) where [`AgentEvent`] streams
//! bare deltas, so the encoder keeps a little state: which message is open,
//! which tool calls have started, which questions are unanswered. It does no
//! I/O and reads no clock, so the same events always give the same frames.
//!
//! The encoder cannot tell when a run is over: a failed attempt under
//! [`RunRetry`](cosmos_llm_tool::RunRetry) sends `Error` and `Timeline`, and
//! only the `RetryDecided` after them says whether another attempt follows.
//! Call [`AgUiEncoder::finish`] when the event channel closes; it closes
//! whatever is open and sends `RUN_FINISHED` or `RUN_ERROR`.
//!
//! # Mapping
//!
//! | `AgentEvent` | AG-UI |
//! |---|---|
//! | first event of the run | `RUN_STARTED` |
//! | `TurnStarted` / `TurnFinished` | `STEP_STARTED` / `STEP_FINISHED` (`stop` in `metadata`) |
//! | `TextDelta` | `TEXT_MESSAGE_START` (assistant), `TEXT_MESSAGE_CONTENT` |
//! | `ThinkingDelta` | `REASONING_START`, `REASONING_MESSAGE_START`, `REASONING_MESSAGE_CONTENT` |
//! | `ToolCallStarted`, `ToolInFlight` | `TOOL_CALL_START` (origin in `metadata`) |
//! | `ToolCallArgsDelta` | `TOOL_CALL_ARGS` |
//! | `ToolCallReady` | `TOOL_CALL_ARGS` (when none streamed), `TOOL_CALL_END` |
//! | `ToolFinished` | `TOOL_CALL_RESULT` (`isError`, `display` in `metadata`) |
//! | `InputDelivered` | a user `TEXT_MESSAGE_*` |
//! | `ApprovalRequested` / `ApprovalResolved` | `ACTIVITY_SNAPSHOT` `cosmos.approval` |
//! | `InputRequested` / `InputResolved` / `InputFailed` | `ACTIVITY_SNAPSHOT` `cosmos.input_request` |
//! | `Raw` | `RAW` |
//! | everything else | `CUSTOM` named `cosmos.<type>`, the whole event as `value` |
//! | `finish` after an unrecovered `Error` | `RUN_ERROR` |
//! | `finish` otherwise | `RUN_FINISHED`; outcome `interrupt` for unanswered questions or approvals, `cancelled` after an interrupt or abort |
//!
//! Every variant is matched by name. `AgentEvent` is `#[non_exhaustive]`, so
//! a variant added later lands in a fallback arm that still sends it, as
//! `CUSTOM` with the whole event, rather than dropping it.
//!
//! Text the model or user wrote, and tool payloads, pass through unchanged.
//! A feed for a browser should normally be redacted: give the encoder an
//! [`EventRedactor`] with [`AgUiEncoder::with_redactor`].
//!
//! # Resuming
//!
//! `seq` starts at 1 and goes up by exactly one per frame. A client that
//! reconnects with the last `seq` it saw (SSE `Last-Event-ID`; see
//! [`AgUiFrame::to_sse`]) gets the rest from [`frames_after`].
//!
//! # Examples
//!
//! ```
//! use cosmos_llm_agent_core::ag_ui::{AgUiEncoder, AgUiKind};
//! use cosmos_llm_tool::AgentEvent;
//!
//! let mut enc = AgUiEncoder::new("thread-1", "run-1");
//! let mut frames = enc.encode(&AgentEvent::TextDelta { text: "Hi".into() });
//! frames.extend(enc.finish());
//!
//! let types: Vec<_> = frames.iter().map(|f| f.event.type_name()).collect();
//! assert_eq!(
//!     types,
//!     ["RUN_STARTED", "TEXT_MESSAGE_START", "TEXT_MESSAGE_CONTENT", "TEXT_MESSAGE_END", "RUN_FINISHED"]
//! );
//! assert_eq!(frames.iter().map(|f| f.seq).collect::<Vec<_>>(), [1, 2, 3, 4, 5]);
//! assert!(matches!(frames[2].event.kind, AgUiKind::TextMessageContent { ref delta, .. } if delta == "Hi"));
//! ```

use std::collections::HashMap;

use cosmos_llm::ContentBlock;
use cosmos_llm::ImageSource;
use cosmos_llm_observe::events::EventRedactor;
use cosmos_llm_tool::human_input::HumanInputRequest;
use cosmos_llm_tool::{
    AgentEvent, ApprovalRequest, RunTimeline, RunVerdict, TokenUsage, ToolOrigin, ToolOutcome,
    TurnStop,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

/// The AG-UI spec version the encoder follows (the `1.0` in
/// `https://ag-ui.com/spec/1.0/schema.json`). Sent as `protocolVersion` on
/// `RUN_STARTED`.
pub const AG_UI_PROTOCOL_VERSION: &str = "1.0";

/// The `activityType` of approval prompts.
pub const APPROVAL_ACTIVITY: &str = "cosmos.approval";

/// The `activityType` of typed questions (`-1134`).
pub const INPUT_ACTIVITY: &str = "cosmos.input_request";

/// The prefix of every `CUSTOM` event name the encoder sends.
pub const CUSTOM_PREFIX: &str = "cosmos.";

/// The tool name used when a call's events arrive before its name is known.
const UNKNOWN_TOOL: &str = "unknown";

/// One AG-UI event and its place in the run.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct AgUiFrame {
    /// Counts from 1 within a run, one per frame.
    pub seq: u64,
    /// The event.
    pub event: AgUiEvent,
}

impl AgUiFrame {
    /// The frame as one Server-Sent Events message: `id` is `seq`, `data` is
    /// the event's JSON. AG-UI's HTTP transport reads only `data`; the `id`
    /// lets a browser resume with `Last-Event-ID`.
    ///
    /// ```
    /// use cosmos_llm_agent_core::ag_ui::AgUiEncoder;
    /// use cosmos_llm_tool::AgentEvent;
    ///
    /// let frames = AgUiEncoder::new("t", "r").encode(&AgentEvent::TurnStarted { turn: 1 });
    /// assert_eq!(
    ///     frames[1].to_sse(),
    ///     "id: 2\ndata: {\"type\":\"STEP_STARTED\",\"stepName\":\"turn 1\",\"metadata\":{\"turn\":1}}\n\n"
    /// );
    /// ```
    pub fn to_sse(&self) -> String {
        let data = serde_json::to_string(&self.event).unwrap_or_else(|_| "{}".into());
        format!("id: {}\ndata: {data}\n\n", self.seq)
    }
}

/// The frames after `seq`, for a client that reconnects having seen `seq`.
/// `frames` must be in order, as an encoder produced them; `seq = 0` gives
/// them all.
///
/// ```
/// use cosmos_llm_agent_core::ag_ui::{frames_after, AgUiEncoder};
/// use cosmos_llm_tool::AgentEvent;
///
/// let mut enc = AgUiEncoder::new("t", "r");
/// let mut log = enc.encode(&AgentEvent::TurnStarted { turn: 1 });
/// log.extend(enc.finish());
/// assert_eq!(frames_after(&log, 1)[0].seq, 2);
/// assert!(frames_after(&log, 99).is_empty());
/// ```
pub fn frames_after(frames: &[AgUiFrame], seq: u64) -> &[AgUiFrame] {
    let start = frames.partition_point(|f| f.seq <= seq);
    &frames[start..]
}

/// An AG-UI event: the type-specific fields, and the fields every event may
/// carry.
///
/// `subagentRunId` is a base field here, so for the `SUBAGENT_*` events,
/// where the spec requires it, it is set on this struct rather than on the
/// variant.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct AgUiEvent {
    /// The type and its fields.
    #[serde(flatten)]
    pub kind: AgUiKind,
    /// Milliseconds since the Unix epoch. The encoder leaves it unset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp: Option<u64>,
    /// The source event, for debugging. The encoder leaves it unset.
    #[serde(default, rename = "rawEvent", skip_serializing_if = "Option::is_none")]
    pub raw_event: Option<Value>,
    /// Extra data for frontends that know to look for it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub metadata: Option<Map<String, Value>>,
    /// The subagent run the event belongs to.
    #[serde(
        default,
        rename = "subagentRunId",
        skip_serializing_if = "Option::is_none"
    )]
    pub subagent_run_id: Option<String>,
}

impl AgUiEvent {
    /// An event with no base fields set.
    pub fn new(kind: AgUiKind) -> Self {
        Self {
            kind,
            timestamp: None,
            raw_event: None,
            metadata: None,
            subagent_run_id: None,
        }
    }

    /// Sets `metadata` from a JSON object; anything else leaves it unset.
    #[must_use]
    pub fn with_metadata(mut self, metadata: Value) -> Self {
        if let Value::Object(m) = metadata {
            self.metadata = Some(m);
        }
        self
    }

    /// The wire `type`, such as `TEXT_MESSAGE_START`.
    pub fn type_name(&self) -> String {
        serde_json::to_value(&self.kind)
            .ok()
            .and_then(|v| v.get("type").and_then(Value::as_str).map(str::to_owned))
            .unwrap_or_default()
    }
}

impl From<AgUiKind> for AgUiEvent {
    fn from(kind: AgUiKind) -> Self {
        Self::new(kind)
    }
}

/// The role of a text message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum TextRole {
    /// Developer instructions.
    Developer,
    /// System instructions.
    System,
    /// The model.
    Assistant,
    /// The person.
    User,
}

/// The role of a reasoning message; AG-UI allows only one.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ReasoningRole {
    /// `"reasoning"`.
    #[default]
    Reasoning,
}

/// How a run ended, on `RUN_FINISHED`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(
    tag = "type",
    rename_all = "snake_case",
    rename_all_fields = "camelCase"
)]
pub enum RunOutcome {
    /// The run completed.
    Success {
        /// Calls the client is expected to run (frontend tools).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pending_tool_call_ids: Option<Vec<String>>,
    },
    /// The run stopped to wait for a person.
    Interrupt {
        /// What it is waiting for.
        interrupts: Vec<Interrupt>,
    },
    /// The run was cancelled.
    Cancelled,
}

/// Something a stopped run is waiting for.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "camelCase")]
pub struct Interrupt {
    /// Echoed back by the client when it resumes.
    pub id: String,
    /// A short code: `input_required` or `approval_required` from this
    /// encoder.
    pub reason: String,
    /// Text for the person.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// The call it belongs to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
    /// A JSON Schema for the answer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_schema: Option<Value>,
    /// When it stops being answerable (RFC 3339).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
}

/// Token counts on `RUN_FINISHED` and `RUN_ERROR`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "camelCase")]
pub struct AgUiTokenUsage {
    /// The provider.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    /// The model.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// Prompt tokens.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_tokens: Option<u64>,
    /// Completion tokens.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_tokens: Option<u64>,
    /// Both.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_tokens: Option<u64>,
    /// Reasoning tokens.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_tokens: Option<u64>,
    /// Prompt tokens read from cache.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cached_input_tokens: Option<u64>,
    /// Prompt tokens written to cache.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_write_input_tokens: Option<u64>,
}

impl From<&TokenUsage> for AgUiTokenUsage {
    fn from(u: &TokenUsage) -> Self {
        Self {
            provider: None,
            model: None,
            input_tokens: Some(u.prompt_tokens),
            output_tokens: Some(u.completion_tokens),
            total_tokens: Some(u.total_tokens),
            reasoning_tokens: Some(u.reasoning_tokens),
            cached_input_tokens: Some(u.cache_read_tokens),
            cache_write_input_tokens: Some(u.cache_write_tokens),
        }
    }
}

/// Every event type in AG-UI [`AG_UI_PROTOCOL_VERSION`], with its fields.
///
/// JSON Patch documents, message lists and tool-result content are kept as
/// plain JSON values: the encoder only passes them through.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(
    tag = "type",
    rename_all = "SCREAMING_SNAKE_CASE",
    rename_all_fields = "camelCase"
)]
#[allow(missing_docs)]
pub enum AgUiKind {
    TextMessageStart {
        message_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        role: Option<TextRole>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
    TextMessageContent {
        message_id: String,
        delta: String,
    },
    TextMessageEnd {
        message_id: String,
    },
    TextMessageChunk {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        message_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        role: Option<TextRole>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        delta: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
    ToolCallStart {
        tool_call_id: String,
        tool_call_name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_message_id: Option<String>,
    },
    ToolCallArgs {
        tool_call_id: String,
        delta: String,
    },
    ToolCallEnd {
        tool_call_id: String,
    },
    ToolCallChunk {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tool_call_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tool_call_name: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_message_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        delta: Option<String>,
    },
    /// `content` is a string or an array of AG-UI content parts.
    ToolCallResult {
        message_id: String,
        tool_call_id: String,
        content: Value,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        role: Option<String>,
    },
    StateSnapshot {
        snapshot: Value,
    },
    /// `delta` is a JSON Patch (RFC 6902).
    StateDelta {
        delta: Vec<Value>,
    },
    MessagesSnapshot {
        messages: Vec<Value>,
    },
    ActivitySnapshot {
        message_id: String,
        activity_type: String,
        content: Value,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        replace: Option<bool>,
    },
    ActivityDelta {
        message_id: String,
        activity_type: String,
        patch: Vec<Value>,
    },
    Raw {
        event: Value,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source: Option<String>,
    },
    Custom {
        name: String,
        value: Value,
    },
    RunStarted {
        thread_id: String,
        run_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        protocol_version: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_run_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        input: Option<Value>,
    },
    RunFinished {
        thread_id: String,
        run_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        result: Option<Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        outcome: Option<RunOutcome>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        usage: Option<Vec<AgUiTokenUsage>>,
    },
    RunError {
        message: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        code: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        usage: Option<Vec<AgUiTokenUsage>>,
    },
    StepStarted {
        step_name: String,
    },
    StepFinished {
        step_name: String,
    },
    ReasoningStart {
        message_id: String,
    },
    ReasoningMessageStart {
        message_id: String,
        #[serde(default)]
        role: ReasoningRole,
    },
    ReasoningMessageContent {
        message_id: String,
        delta: String,
    },
    ReasoningMessageEnd {
        message_id: String,
    },
    ReasoningMessageChunk {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        message_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        delta: Option<String>,
    },
    ReasoningEnd {
        message_id: String,
    },
    /// `subtype` is `tool-call` or `message`.
    ReasoningEncryptedValue {
        subtype: String,
        entity_id: String,
        encrypted_value: String,
    },
    SubagentStarted {
        name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        description: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_subagent_run_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_tool_call_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_message_id: Option<String>,
    },
    /// `outcome` is `{"type":"success"}` or `{"type":"suspended",
    /// "interruptIds":[...]}`.
    SubagentFinished {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        result: Option<Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        outcome: Option<Value>,
    },
    SubagentError {
        message: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        code: Option<String>,
    },
}

/// What the encoder knows about one tool call.
#[derive(Debug, Clone, Default)]
struct CallState {
    started: bool,
    args_sent: bool,
    ended: bool,
}

/// Lowers [`AgentEvent`]s into AG-UI frames for one run. See the
/// [module docs](self).
#[derive(Debug)]
pub struct AgUiEncoder {
    thread_id: String,
    run_id: String,
    seq: u64,
    next_id: u64,
    started: bool,
    finished: bool,
    attempt: u32,
    step: Option<String>,
    text: Option<String>,
    last_text: Option<String>,
    reasoning: Option<String>,
    calls: HashMap<String, CallState>,
    /// In order of arrival, so a dangling call is closed in a stable order.
    call_order: Vec<String>,
    approvals: Vec<ApprovalRequest>,
    inputs: Vec<HumanInputRequest>,
    error: Option<(String, bool)>,
    verdict: Option<RunVerdict>,
    timeline: Option<RunTimeline>,
    usage: Option<TokenUsage>,
    last_stop: Option<TurnStop>,
    redactor: Option<EventRedactor>,
}

impl AgUiEncoder {
    /// An encoder for run `run_id` of conversation `thread_id`.
    pub fn new(thread_id: impl Into<String>, run_id: impl Into<String>) -> Self {
        Self {
            thread_id: thread_id.into(),
            run_id: run_id.into(),
            seq: 0,
            next_id: 0,
            started: false,
            finished: false,
            attempt: 1,
            step: None,
            text: None,
            last_text: None,
            reasoning: None,
            calls: HashMap::new(),
            call_order: Vec::new(),
            approvals: Vec::new(),
            inputs: Vec::new(),
            error: None,
            verdict: None,
            timeline: None,
            usage: None,
            last_stop: None,
            redactor: None,
        }
    }

    /// Redacts every event with `redactor` before encoding it.
    #[must_use]
    pub fn with_redactor(mut self, redactor: EventRedactor) -> Self {
        self.redactor = Some(redactor);
        self
    }

    /// The redactor, for its counts.
    pub fn redactor(&self) -> Option<&EventRedactor> {
        self.redactor.as_ref()
    }

    /// The `seq` of the last frame produced; 0 before the first.
    pub fn seq(&self) -> u64 {
        self.seq
    }

    /// Whether [`finish`](Self::finish) has sent the run's last frame.
    pub fn is_finished(&self) -> bool {
        self.finished
    }

    /// Encodes every event, then [`finish`](Self::finish)es.
    pub fn encode_all<'a, I>(&mut self, events: I) -> Vec<AgUiFrame>
    where
        I: IntoIterator<Item = &'a AgentEvent>,
    {
        let mut out = Vec::new();
        for e in events {
            out.extend(self.encode(e));
        }
        out.extend(self.finish());
        out
    }

    /// A `CUSTOM` event named `name`, for things outside the loop's stream
    /// (the core's own events, an exec result). Starts the run if needed.
    pub fn custom(&mut self, name: impl Into<String>, value: Value) -> Vec<AgUiFrame> {
        let mut out = Vec::new();
        self.start_run(&mut out);
        self.push(
            &mut out,
            AgUiKind::Custom {
                name: name.into(),
                value,
            },
        );
        out
    }

    /// Lowers one event. See the [module docs](self) for the mapping.
    pub fn encode(&mut self, event: &AgentEvent) -> Vec<AgUiFrame> {
        let redacted;
        let event = match self.redactor.as_mut() {
            Some(r) => {
                redacted = r.redact_event(event);
                &redacted
            }
            None => event,
        };
        let mut out = Vec::new();
        self.start_run(&mut out);
        match event {
            AgentEvent::TurnStarted { turn } => {
                self.close_content(&mut out);
                self.close_step(&mut out, None);
                let name = self.step_name(*turn);
                self.step = Some(name.clone());
                self.last_text = None;
                self.push_with(
                    &mut out,
                    AgUiKind::StepStarted { step_name: name },
                    json!({ "turn": turn }),
                );
            }
            AgentEvent::TextDelta { text } => {
                self.close_reasoning(&mut out);
                if text.is_empty() {
                    return out;
                }
                let id = self.open_text(&mut out, TextRole::Assistant);
                self.push(
                    &mut out,
                    AgUiKind::TextMessageContent {
                        message_id: id,
                        delta: text.clone(),
                    },
                );
            }
            AgentEvent::ThinkingDelta { text } => {
                self.close_text(&mut out);
                if text.is_empty() {
                    return out;
                }
                let id = self.open_reasoning(&mut out);
                self.push(
                    &mut out,
                    AgUiKind::ReasoningMessageContent {
                        message_id: id,
                        delta: text.clone(),
                    },
                );
            }
            AgentEvent::ToolCallStarted {
                call_id,
                name,
                origin,
            } => {
                self.close_content(&mut out);
                if !self.start_call(&mut out, call_id, name, origin) {
                    self.push_custom(&mut out, event);
                }
            }
            AgentEvent::ToolInFlight {
                call_id,
                name,
                origin,
            } => {
                self.close_content(&mut out);
                if !self.start_call(&mut out, call_id, name, origin) {
                    self.push_custom(&mut out, event);
                }
            }
            AgentEvent::ToolCallArgsDelta { call_id, delta } => {
                self.close_content(&mut out);
                self.start_call(&mut out, call_id, UNKNOWN_TOOL, &ToolOrigin::Native);
                if delta.is_empty() {
                    return out;
                }
                self.call(call_id).args_sent = true;
                self.push(
                    &mut out,
                    AgUiKind::ToolCallArgs {
                        tool_call_id: call_id.clone(),
                        delta: delta.clone(),
                    },
                );
            }
            AgentEvent::ToolCallReady {
                call_id,
                name,
                input,
                origin,
            } => {
                self.close_content(&mut out);
                self.start_call(&mut out, call_id, name, origin);
                let state = self.call(call_id).clone();
                if state.ended {
                    self.push_custom(&mut out, event);
                    return out;
                }
                if !state.args_sent {
                    self.call(call_id).args_sent = true;
                    self.push(
                        &mut out,
                        AgUiKind::ToolCallArgs {
                            tool_call_id: call_id.clone(),
                            delta: input.to_string(),
                        },
                    );
                }
                self.end_call(&mut out, call_id);
            }
            AgentEvent::ToolCallTarget { .. }
            | AgentEvent::ThinkingTokens { .. }
            | AgentEvent::ToolStarted { .. }
            | AgentEvent::ToolOutputDelta { .. }
            | AgentEvent::Usage { .. }
            | AgentEvent::LoopWarned { .. }
            | AgentEvent::LoopHalted { .. }
            | AgentEvent::StreamWarning { .. }
            | AgentEvent::Marker { .. }
            | AgentEvent::DeadlineReached { .. }
            | AgentEvent::SessionReseeded { .. } => {
                if let AgentEvent::Usage { total, .. } = event {
                    self.usage = Some(*total);
                }
                self.push_custom(&mut out, event);
            }
            AgentEvent::ApprovalRequested { request } => {
                self.close_content(&mut out);
                self.approvals.retain(|a| a.call_id != request.call_id);
                self.approvals.push(request.clone());
                self.push(
                    &mut out,
                    AgUiKind::ActivitySnapshot {
                        message_id: self.approval_id(&request.call_id),
                        activity_type: APPROVAL_ACTIVITY.into(),
                        content: json!({ "status": "pending", "request": request }),
                        replace: None,
                    },
                );
            }
            AgentEvent::ApprovalResolved { call_id, decision } => {
                let request = take(&mut self.approvals, |a| a.call_id == *call_id);
                let mut content = json!({ "status": "resolved", "decision": decision });
                if let Some(r) = request {
                    content["request"] = json!(r);
                }
                self.push(
                    &mut out,
                    AgUiKind::ActivitySnapshot {
                        message_id: self.approval_id(call_id),
                        activity_type: APPROVAL_ACTIVITY.into(),
                        content,
                        replace: Some(true),
                    },
                );
            }
            AgentEvent::InputRequested { request } => {
                self.close_content(&mut out);
                self.inputs.retain(|r| r.id != request.id);
                self.inputs.push(request.clone());
                self.push(
                    &mut out,
                    AgUiKind::ActivitySnapshot {
                        message_id: self.input_id(&request.id),
                        activity_type: INPUT_ACTIVITY.into(),
                        content: json!({ "status": "pending", "request": request }),
                        replace: None,
                    },
                );
            }
            AgentEvent::InputResolved {
                request_id,
                response,
            } => {
                let content = json!({ "status": "resolved", "response": response });
                self.input_closed(&mut out, request_id, content);
            }
            AgentEvent::InputFailed { request_id, error } => {
                let content = json!({ "status": "failed", "error": error });
                self.input_closed(&mut out, request_id, content);
            }
            AgentEvent::ToolFinished { call_id, result } => {
                self.close_content(&mut out);
                self.start_call(&mut out, call_id, UNKNOWN_TOOL, &ToolOrigin::Native);
                self.end_call(&mut out, call_id);
                let message_id = format!("{}-result-{call_id}", self.run_id);
                let kind = AgUiKind::ToolCallResult {
                    message_id,
                    tool_call_id: call_id.clone(),
                    content: result_content(result),
                    role: Some("tool".into()),
                };
                self.push_with(&mut out, kind, result_metadata(result));
            }
            AgentEvent::InputDelivered { text } => {
                self.close_content(&mut out);
                let id = self.open_text(&mut out, TextRole::User);
                if !text.is_empty() {
                    self.push(
                        &mut out,
                        AgUiKind::TextMessageContent {
                            message_id: id,
                            delta: text.clone(),
                        },
                    );
                }
                self.close_text(&mut out);
            }
            AgentEvent::TurnFinished { turn, stop } => {
                self.close_content(&mut out);
                self.close_calls(&mut out);
                self.last_stop = Some(*stop);
                if self.step.is_none() {
                    let name = self.step_name(*turn);
                    self.push(
                        &mut out,
                        AgUiKind::StepStarted {
                            step_name: name.clone(),
                        },
                    );
                    self.step = Some(name);
                }
                self.close_step(&mut out, Some(json!({ "turn": turn, "stop": stop })));
            }
            AgentEvent::Error { message, retryable } => {
                self.close_content(&mut out);
                self.error = Some((message.clone(), *retryable));
                self.push_custom(&mut out, event);
            }
            AgentEvent::RetryDecided { decision, .. } => {
                if decision.delay().is_some() {
                    // Another attempt follows in the same AG-UI run.
                    self.error = None;
                    self.attempt += 1;
                }
                self.push_custom(&mut out, event);
            }
            AgentEvent::RunVerdict { verdict } => {
                self.verdict = Some(verdict.clone());
                self.push_custom(&mut out, event);
            }
            AgentEvent::Timeline { timeline } => {
                self.timeline = Some(timeline.clone());
                self.push_custom(&mut out, event);
            }
            AgentEvent::Raw { source, value } => {
                self.push(
                    &mut out,
                    AgUiKind::Raw {
                        event: value.clone(),
                        source: Some(source.clone()),
                    },
                );
            }
            // `AgentEvent` is non-exhaustive: a variant added after this
            // encoder still reaches the client, whole, as CUSTOM.
            _ => self.push_custom(&mut out, event),
        }
        out
    }

    /// Closes whatever is open and sends the run's last frame: `RUN_ERROR`
    /// when the last attempt failed, otherwise `RUN_FINISHED`. Calling it
    /// again returns nothing.
    pub fn finish(&mut self) -> Vec<AgUiFrame> {
        let mut out = Vec::new();
        if self.finished {
            return out;
        }
        self.start_run(&mut out);
        self.close_content(&mut out);
        self.close_calls(&mut out);
        self.close_step(&mut out, None);
        let usage = self.usage.as_ref().map(|u| vec![AgUiTokenUsage::from(u)]);
        let kind = match self.error.take() {
            Some((message, retryable)) => AgUiKind::RunError {
                message,
                code: Some(if retryable { "retryable" } else { "failed" }.into()),
                usage,
            },
            None => {
                let mut result = Map::new();
                if let Some(v) = &self.verdict {
                    result.insert("verdict".into(), json!(v));
                }
                if let Some(t) = &self.timeline {
                    result.insert("timeline".into(), json!(t));
                }
                AgUiKind::RunFinished {
                    thread_id: self.thread_id.clone(),
                    run_id: self.run_id.clone(),
                    result: (!result.is_empty()).then_some(Value::Object(result)),
                    outcome: Some(self.outcome()),
                    usage,
                }
            }
        };
        self.push(&mut out, kind);
        self.finished = true;
        out
    }

    fn outcome(&self) -> RunOutcome {
        let mut interrupts: Vec<Interrupt> = self
            .inputs
            .iter()
            .map(|r| Interrupt {
                id: r.id.clone(),
                reason: "input_required".into(),
                message: Some(r.prompt.clone()),
                tool_call_id: None,
                response_schema: (!r.schema.is_null()).then(|| r.schema.clone()),
                expires_at: None,
            })
            .collect();
        interrupts.extend(self.approvals.iter().map(|a| Interrupt {
            id: self.approval_id(&a.call_id),
            reason: "approval_required".into(),
            message: Some(format!("Allow {}?", a.tool)),
            tool_call_id: Some(a.call_id.clone()),
            response_schema: None,
            expires_at: None,
        }));
        if !interrupts.is_empty() {
            return RunOutcome::Interrupt { interrupts };
        }
        match self.last_stop {
            Some(TurnStop::Interrupted | TurnStop::Aborted) => RunOutcome::Cancelled,
            _ => RunOutcome::Success {
                pending_tool_call_ids: None,
            },
        }
    }

    fn push(&mut self, out: &mut Vec<AgUiFrame>, kind: AgUiKind) {
        self.seq += 1;
        out.push(AgUiFrame {
            seq: self.seq,
            event: AgUiEvent::new(kind),
        });
    }

    fn push_with(&mut self, out: &mut Vec<AgUiFrame>, kind: AgUiKind, metadata: Value) {
        self.push(out, kind);
        if let Some(last) = out.last_mut() {
            last.event = last.event.clone().with_metadata(metadata);
        }
    }

    /// `CUSTOM` named `cosmos.<type>`, carrying the whole event.
    fn push_custom(&mut self, out: &mut Vec<AgUiFrame>, event: &AgentEvent) {
        let value = serde_json::to_value(event).unwrap_or(Value::Null);
        let ty = value
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("event")
            .to_owned();
        self.push(
            out,
            AgUiKind::Custom {
                name: format!("{CUSTOM_PREFIX}{ty}"),
                value,
            },
        );
    }

    fn start_run(&mut self, out: &mut Vec<AgUiFrame>) {
        if self.started {
            return;
        }
        self.started = true;
        self.push(
            out,
            AgUiKind::RunStarted {
                thread_id: self.thread_id.clone(),
                run_id: self.run_id.clone(),
                protocol_version: Some(AG_UI_PROTOCOL_VERSION.into()),
                parent_run_id: None,
                input: None,
            },
        );
    }

    fn step_name(&self, turn: u32) -> String {
        if self.attempt > 1 {
            format!("attempt {} turn {turn}", self.attempt)
        } else {
            format!("turn {turn}")
        }
    }

    fn close_step(&mut self, out: &mut Vec<AgUiFrame>, metadata: Option<Value>) {
        if let Some(step_name) = self.step.take() {
            let kind = AgUiKind::StepFinished { step_name };
            match metadata {
                Some(m) => self.push_with(out, kind, m),
                None => self.push(out, kind),
            }
        }
    }

    fn fresh_id(&mut self, what: &str) -> String {
        self.next_id += 1;
        format!("{}-{what}-{}", self.run_id, self.next_id)
    }

    fn approval_id(&self, call_id: &str) -> String {
        format!("{}-approval-{call_id}", self.run_id)
    }

    fn input_id(&self, request_id: &str) -> String {
        format!("{}-input-{request_id}", self.run_id)
    }

    fn open_text(&mut self, out: &mut Vec<AgUiFrame>, role: TextRole) -> String {
        if let Some(id) = &self.text {
            return id.clone();
        }
        let id = self.fresh_id("msg");
        self.push(
            out,
            AgUiKind::TextMessageStart {
                message_id: id.clone(),
                role: Some(role),
                name: None,
            },
        );
        if role == TextRole::Assistant {
            self.last_text = Some(id.clone());
        }
        self.text = Some(id.clone());
        id
    }

    fn close_text(&mut self, out: &mut Vec<AgUiFrame>) {
        if let Some(message_id) = self.text.take() {
            self.push(out, AgUiKind::TextMessageEnd { message_id });
        }
    }

    fn open_reasoning(&mut self, out: &mut Vec<AgUiFrame>) -> String {
        if let Some(id) = &self.reasoning {
            return id.clone();
        }
        let id = self.fresh_id("reasoning");
        self.push(
            out,
            AgUiKind::ReasoningStart {
                message_id: id.clone(),
            },
        );
        self.push(
            out,
            AgUiKind::ReasoningMessageStart {
                message_id: id.clone(),
                role: ReasoningRole::Reasoning,
            },
        );
        self.reasoning = Some(id.clone());
        id
    }

    fn close_reasoning(&mut self, out: &mut Vec<AgUiFrame>) {
        if let Some(id) = self.reasoning.take() {
            self.push(
                out,
                AgUiKind::ReasoningMessageEnd {
                    message_id: id.clone(),
                },
            );
            self.push(out, AgUiKind::ReasoningEnd { message_id: id });
        }
    }

    fn close_content(&mut self, out: &mut Vec<AgUiFrame>) {
        self.close_text(out);
        self.close_reasoning(out);
    }

    fn call(&mut self, call_id: &str) -> &mut CallState {
        if !self.calls.contains_key(call_id) {
            self.call_order.push(call_id.to_owned());
        }
        self.calls.entry(call_id.to_owned()).or_default()
    }

    /// Sends `TOOL_CALL_START` unless the call has started already; returns
    /// whether it did.
    fn start_call(
        &mut self,
        out: &mut Vec<AgUiFrame>,
        call_id: &str,
        name: &str,
        origin: &ToolOrigin,
    ) -> bool {
        if self.call(call_id).started {
            return false;
        }
        self.call(call_id).started = true;
        let kind = AgUiKind::ToolCallStart {
            tool_call_id: call_id.to_owned(),
            tool_call_name: name.to_owned(),
            parent_message_id: self.last_text.clone(),
        };
        if origin.is_native() {
            self.push(out, kind);
        } else {
            self.push_with(out, kind, json!({ "origin": origin }));
        }
        true
    }

    fn end_call(&mut self, out: &mut Vec<AgUiFrame>, call_id: &str) {
        let state = self.call(call_id);
        if state.ended {
            return;
        }
        state.ended = true;
        self.push(
            out,
            AgUiKind::ToolCallEnd {
                tool_call_id: call_id.to_owned(),
            },
        );
    }

    /// Ends every call that started and never got its arguments complete,
    /// such as one cut off by an interrupt.
    fn close_calls(&mut self, out: &mut Vec<AgUiFrame>) {
        let open: Vec<String> = self
            .call_order
            .iter()
            .filter(|id| self.calls.get(*id).is_some_and(|c| c.started && !c.ended))
            .cloned()
            .collect();
        for id in open {
            self.end_call(out, &id);
        }
    }

    fn input_closed(&mut self, out: &mut Vec<AgUiFrame>, request_id: &str, mut content: Value) {
        if let Some(r) = take(&mut self.inputs, |r| r.id == request_id) {
            content["request"] = json!(r);
        }
        self.push(
            out,
            AgUiKind::ActivitySnapshot {
                message_id: self.input_id(request_id),
                activity_type: INPUT_ACTIVITY.into(),
                content,
                replace: Some(true),
            },
        );
    }
}

fn take<T>(items: &mut Vec<T>, pred: impl Fn(&T) -> bool) -> Option<T> {
    let at = items.iter().position(pred)?;
    Some(items.remove(at))
}

/// A string when the result is all text, AG-UI content parts otherwise.
fn result_content(result: &ToolOutcome) -> Value {
    if result
        .content
        .iter()
        .all(|b| matches!(b, ContentBlock::Text { .. }))
    {
        return Value::String(result.as_text());
    }
    Value::Array(result.content.iter().map(content_part).collect())
}

fn content_part(block: &ContentBlock) -> Value {
    match block {
        ContentBlock::Text { text } => json!({ "type": "text", "text": text }),
        ContentBlock::Image {
            source: ImageSource::Base64 { media_type, data },
        } => json!({
            "type": "image",
            "source": { "type": "data", "value": data, "mimeType": media_type },
        }),
        ContentBlock::Image {
            source: ImageSource::Url { url },
        } => json!({ "type": "image", "source": { "type": "url", "value": url } }),
        // No AG-UI part fits a nested tool block or reasoning; keep it
        // readable as text rather than lose it.
        other => json!({
            "type": "text",
            "text": serde_json::to_string(other).unwrap_or_default(),
        }),
    }
}

fn result_metadata(result: &ToolOutcome) -> Value {
    let mut m = Map::new();
    m.insert("isError".into(), json!(result.is_error));
    if let Some(d) = &result.display {
        m.insert("display".into(), d.clone());
    }
    if result.truncated {
        m.insert("truncated".into(), json!(true));
    }
    if let Some(p) = &result.spill_path {
        m.insert("spillPath".into(), json!(p));
    }
    Value::Object(m)
}
