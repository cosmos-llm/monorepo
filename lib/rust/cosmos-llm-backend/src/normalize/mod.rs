//! Turning each backend's stream into our [`AgentEvent`]s.
//!
//! One [`Normalizer`] per stream format reads [`Frame`]s and returns events
//! in the order the loop's own events come in:
//!
//! - a turn is one model call and the tools it asked for, from
//!   `TurnStarted` to `TurnFinished`, where the backend's stream shows the
//!   boundary (Claude Code's messages, OpenCode's steps); otherwise the
//!   backend's whole turn is one;
//! - a tool call is `ToolCallStarted`, `ToolCallArgsDelta`s, `ToolCallReady`
//!   and `ToolStarted` (the backend runs it), then `ToolFinished`. Calls carry
//!   [`ToolOrigin::Backend`] with the backend's own tool name, and their
//!   names are mapped by a [`ToolNameMap`];
//! - `Usage` comes before the last `TurnFinished`.
//!
//! There are no approval events from the CLI formats: the backend decides,
//! under the posture it was launched with. ACP is the exception; its client
//! (`acp`, behind the `acp` feature) asks our approver and sends `ApprovalRequested` and
//! `ApprovalResolved` between a call's `ToolCallReady` and `ToolStarted`.

#[cfg(feature = "acp")]
pub(crate) mod acp;
mod claude;
mod codex;
pub(crate) mod codex_app;
mod gemini;
mod opencode;
pub(crate) mod pi;
mod plain;

use std::collections::{HashMap, HashSet};

use cosmos_llm::CostStatus;
use cosmos_llm_tool::{
    AgentEvent, PartialArgsFieldExtractor, TokenUsage, ToolOrigin, ToolOutcome, TurnStop,
};
use serde_json::Value;

use crate::framer::Frame;
use crate::spec::StreamFormat;
use crate::tool_names::ToolNameMap;

/// Reads one backend's frames and returns our events.
pub trait Normalizer: Send {
    /// Handles one frame.
    fn feed(&mut self, frame: Frame) -> Vec<AgentEvent>;
    /// The stream ended: closes an open turn.
    fn finish(&mut self) -> Vec<AgentEvent>;
    /// The run was interrupted: ends an open turn with
    /// [`TurnStop::Interrupted`].
    fn interrupt(&mut self) -> Vec<AgentEvent>;
    /// The backend's own session id, once it has said it.
    fn session_id(&self) -> Option<&str>;
    /// The backend said its turn is over (a result frame or equivalent).
    fn ended(&self) -> bool;
    /// An `Error` event was sent.
    fn errored(&self) -> bool;
    /// The stream carried the backend's structured sign that a turn ended
    /// before any model call (for Claude Code, an error `result` with no
    /// turns and no API time). For a turn that tried to resume, that means
    /// the stored session was rejected; for any other turn it means
    /// nothing. See [`crate::resume::ResumeFailure`].
    fn resume_rejected(&self) -> bool {
        false
    }
}

/// Settings for a normalizer.
#[derive(Debug, Clone)]
#[non_exhaustive]
pub struct NormalizeOptions {
    /// The backend's id, for [`ToolOrigin::Backend`] and `Raw` events.
    pub backend: String,
    /// How tool names are mapped.
    pub tool_names: ToolNameMap,
    /// Send frames no other event carries as `AgentEvent::Raw`.
    pub emit_raw: bool,
}

impl NormalizeOptions {
    /// Built-in tool names, no raw frames.
    pub fn new(backend: impl Into<String>) -> Self {
        Self {
            backend: backend.into(),
            tool_names: ToolNameMap::builtin(),
            emit_raw: false,
        }
    }

    /// Sets the tool-name map.
    #[must_use]
    pub fn tool_names(mut self, map: ToolNameMap) -> Self {
        self.tool_names = map;
        self
    }

    /// Sends unrecognized frames as `Raw` events.
    #[must_use]
    pub fn emit_raw(mut self, on: bool) -> Self {
        self.emit_raw = on;
        self
    }
}

/// The format has no normalizer yet.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("no normalizer for stream format {0:?}")]
pub struct Unsupported(pub StreamFormat);

/// The normalizer for a stream format.
///
/// # Errors
///
/// [`Unsupported`] for [`StreamFormat::AcpJsonRpc`] without the `acp`
/// feature. With it, the ACP normalizer reads a recorded agent's stdout
/// (JSON-RPC messages, one per frame) for replay and fixtures; a live run
/// needs the client, which [`crate::run()`] uses for ACP specs.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::framer::Frame;
/// use cosmos_llm_backend::normalize::{for_format, NormalizeOptions};
/// use cosmos_llm_backend::StreamFormat;
/// use cosmos_llm_tool::AgentEvent;
/// use serde_json::json;
///
/// let mut n = for_format(StreamFormat::GeminiStreamJson, NormalizeOptions::new("gemini")).unwrap();
/// let events = n.feed(Frame::Json(json!({"type": "message", "role": "assistant", "content": "Hi", "delta": true})));
/// assert_eq!(events[0], AgentEvent::TurnStarted { turn: 1 });
/// assert_eq!(events[1], AgentEvent::TextDelta { text: "Hi".into() });
/// ```
pub fn for_format(
    format: StreamFormat,
    options: NormalizeOptions,
) -> Result<Box<dyn Normalizer>, Unsupported> {
    let out = Emitter::new(options);
    Ok(match format {
        StreamFormat::ClaudeStreamJson => Box::new(Driver::new(claude::Claude::default(), out)),
        StreamFormat::CodexJson => Box::new(Driver::new(codex::Codex::default(), out)),
        StreamFormat::OpencodeJson => Box::new(Driver::new(opencode::OpenCode, out)),
        StreamFormat::GeminiStreamJson => Box::new(Driver::new(gemini::Gemini, out)),
        StreamFormat::Plain => Box::new(Driver::new(plain::Plain, out)),
        StreamFormat::CodexAppServer => Box::new(codex_app::CodexAppStream::from_emitter(out)),
        StreamFormat::PiRpc => Box::new(pi::PiStream::from_emitter(out)),
        #[cfg(feature = "acp")]
        StreamFormat::AcpJsonRpc => Box::new(acp::AcpStream::from_emitter(out)),
        #[allow(unreachable_patterns)]
        other => return Err(Unsupported(other)),
    })
}

/// A per-format frame parser writing into an [`Emitter`].
trait Parser: Send {
    fn frame(&mut self, out: &mut Emitter, frame: Frame);
}

struct Driver<P> {
    parser: P,
    out: Emitter,
}

impl<P: Parser> Driver<P> {
    fn new(parser: P, out: Emitter) -> Self {
        Self { parser, out }
    }
}

impl<P: Parser> Normalizer for Driver<P> {
    fn feed(&mut self, frame: Frame) -> Vec<AgentEvent> {
        self.parser.frame(&mut self.out, frame);
        self.out.take()
    }

    fn finish(&mut self) -> Vec<AgentEvent> {
        self.out.close_turn(TurnStop::EndTurn);
        self.out.take()
    }

    fn interrupt(&mut self) -> Vec<AgentEvent> {
        self.out.interrupt();
        self.out.take()
    }

    fn session_id(&self) -> Option<&str> {
        self.out.session_id.as_deref()
    }

    fn ended(&self) -> bool {
        self.out.ended
    }

    fn errored(&self) -> bool {
        self.out.errored
    }

    fn resume_rejected(&self) -> bool {
        self.out.resume_rejected
    }
}

#[derive(Debug, Default)]
struct Call {
    started: bool,
    ready: bool,
    running: bool,
    finished: bool,
    scanner: Option<PartialArgsFieldExtractor>,
}

/// Shared event bookkeeping: turns, tool-call order, usage totals.
pub(crate) struct Emitter {
    options: NormalizeOptions,
    events: Vec<AgentEvent>,
    turn: u32,
    open: bool,
    pending_end: Option<TurnStop>,
    calls: HashMap<String, Call>,
    total: TokenUsage,
    pub(crate) session_id: Option<String>,
    pub(crate) ended: bool,
    pub(crate) errored: bool,
    pub(crate) resume_rejected: bool,
}

impl Emitter {
    pub(crate) fn new(options: NormalizeOptions) -> Self {
        Self {
            options,
            events: Vec::new(),
            turn: 0,
            open: false,
            pending_end: None,
            calls: HashMap::new(),
            total: TokenUsage::default(),
            session_id: None,
            ended: false,
            errored: false,
            resume_rejected: false,
        }
    }

    pub(crate) fn take(&mut self) -> Vec<AgentEvent> {
        std::mem::take(&mut self.events)
    }

    pub(crate) fn push(&mut self, e: AgentEvent) {
        self.events.push(e);
    }

    fn flush_pending(&mut self) {
        if let Some(stop) = self.pending_end.take() {
            self.push(AgentEvent::TurnFinished {
                turn: self.turn,
                stop,
            });
        }
    }

    /// Starts a new turn, closing the previous one first.
    pub(crate) fn begin_turn(&mut self) {
        self.flush_pending();
        if self.open {
            self.push(AgentEvent::TurnFinished {
                turn: self.turn,
                stop: TurnStop::ToolUse,
            });
        }
        self.turn += 1;
        self.open = true;
        self.push(AgentEvent::TurnStarted { turn: self.turn });
    }

    pub(crate) fn ensure_turn(&mut self) {
        if !self.open {
            self.begin_turn();
        }
    }

    pub(crate) fn is_open(&self) -> bool {
        self.open
    }

    /// The backend said the turn ended. The `TurnFinished` waits for the
    /// next turn or the end of the run, so tool results and the run's
    /// `Usage` that arrive after the model stopped still come before it.
    pub(crate) fn end_turn(&mut self, stop: TurnStop) {
        if !self.open {
            return;
        }
        self.open = false;
        self.pending_end = Some(stop);
    }

    /// Sends the held end, or ends an open turn with `stop`.
    pub(crate) fn close_turn(&mut self, stop: TurnStop) {
        if self.pending_end.is_some() {
            self.flush_pending();
        } else if self.open {
            self.open = false;
            self.push(AgentEvent::TurnFinished {
                turn: self.turn,
                stop,
            });
        }
    }

    pub(crate) fn interrupt(&mut self) {
        if self.open || self.pending_end.is_some() {
            self.open = false;
            self.pending_end = None;
            self.push(AgentEvent::TurnFinished {
                turn: self.turn,
                stop: TurnStop::Interrupted,
            });
        }
    }

    pub(crate) fn text(&mut self, text: &str) {
        if text.is_empty() {
            return;
        }
        self.ensure_turn();
        self.push(AgentEvent::TextDelta { text: text.into() });
    }

    pub(crate) fn thinking(&mut self, text: &str) {
        if text.is_empty() {
            return;
        }
        self.ensure_turn();
        self.push(AgentEvent::ThinkingDelta { text: text.into() });
    }

    pub(crate) fn thinking_tokens(&mut self, tokens: u64) {
        self.ensure_turn();
        self.push(AgentEvent::ThinkingTokens { tokens });
    }

    pub(crate) fn origin(&self, raw: &str) -> ToolOrigin {
        ToolOrigin::backend(self.options.backend.clone(), raw)
    }

    pub(crate) fn name(&self, raw: &str) -> String {
        self.options.tool_names.canonical(raw).to_owned()
    }

    /// The model began a call; its arguments will stream.
    pub(crate) fn tool_started(&mut self, id: &str, raw: &str) {
        self.ensure_turn();
        if self.calls.get(id).is_some_and(|c| c.started) {
            return;
        }
        let (name, origin) = (self.name(raw), self.origin(raw));
        let scanner = PartialArgsFieldExtractor::for_write_tool(raw)
            .or_else(|| PartialArgsFieldExtractor::for_write_tool(&name));
        let call = self.calls.entry(id.to_owned()).or_default();
        call.started = true;
        call.scanner = scanner;
        self.push(AgentEvent::ToolCallStarted {
            call_id: id.into(),
            name,
            origin,
        });
    }

    pub(crate) fn tool_args_delta(&mut self, id: &str, delta: &str) {
        let target = self
            .calls
            .get_mut(id)
            .and_then(|c| c.scanner.as_mut())
            .and_then(|s| s.push(delta).into_iter().next());
        self.push(AgentEvent::ToolCallArgsDelta {
            call_id: id.into(),
            delta: delta.into(),
        });
        if let Some(hit) = target {
            self.push(AgentEvent::ToolCallTarget {
                call_id: id.into(),
                path: hit.value,
            });
        }
    }

    /// The backend is running a call whose arguments are not known yet.
    pub(crate) fn tool_in_flight(&mut self, id: &str, raw: &str) {
        self.ensure_turn();
        let call = self.calls.entry(id.to_owned()).or_default();
        if call.running {
            return;
        }
        call.running = true;
        call.started = true;
        let (name, origin) = (self.name(raw), self.origin(raw));
        self.push(AgentEvent::ToolInFlight {
            call_id: id.into(),
            name,
            origin,
        });
    }

    /// The call's arguments are known, and the backend runs it.
    pub(crate) fn tool_ready(&mut self, id: &str, raw: &str, input: Value) {
        self.tool_started(id, raw);
        let call = self.calls.entry(id.to_owned()).or_default();
        if call.ready {
            return;
        }
        call.ready = true;
        let in_flight = call.running;
        call.running = true;
        let (name, origin) = (self.name(raw), self.origin(raw));
        self.push(AgentEvent::ToolCallReady {
            call_id: id.into(),
            name,
            input,
            origin,
        });
        if !in_flight {
            self.push(AgentEvent::ToolStarted { call_id: id.into() });
        }
    }

    /// The call's arguments are known, but it waits (for approval) before
    /// the backend runs it: no `ToolStarted` yet.
    pub(crate) fn tool_ready_waiting(&mut self, id: &str, raw: &str, input: Value) {
        self.tool_started(id, raw);
        let call = self.calls.entry(id.to_owned()).or_default();
        if call.ready {
            return;
        }
        call.ready = true;
        let (name, origin) = (self.name(raw), self.origin(raw));
        self.push(AgentEvent::ToolCallReady {
            call_id: id.into(),
            name,
            input,
            origin,
        });
    }

    /// The backend began running a call: `ToolStarted` once its arguments
    /// are known, `ToolInFlight` before.
    pub(crate) fn tool_running(&mut self, id: &str, raw: &str) {
        let ready = self.calls.get(id).is_some_and(|c| c.ready);
        if !ready {
            self.tool_in_flight(id, raw);
            return;
        }
        let call = self.calls.entry(id.to_owned()).or_default();
        if call.running {
            return;
        }
        call.running = true;
        self.push(AgentEvent::ToolStarted { call_id: id.into() });
    }

    /// `(ready, finished)` for a call that was started, or `None`.
    pub(crate) fn call_state(&self, id: &str) -> Option<(bool, bool)> {
        self.calls
            .get(id)
            .filter(|c| c.started)
            .map(|c| (c.ready, c.finished))
    }

    /// Output a running call printed.
    pub(crate) fn tool_output(&mut self, id: &str, chunk: &str) {
        if chunk.is_empty() {
            return;
        }
        self.push(AgentEvent::ToolOutputDelta {
            call_id: id.into(),
            chunk: chunk.into(),
        });
    }

    /// The backend's own name for this format, for messages.
    pub(crate) fn backend(&self) -> &str {
        &self.options.backend
    }

    pub(crate) fn tool_finished(&mut self, id: &str, result: ToolOutcome) {
        let call = self.calls.entry(id.to_owned()).or_default();
        if call.finished {
            return;
        }
        call.finished = true;
        self.push(AgentEvent::ToolFinished {
            call_id: id.into(),
            result,
        });
    }

    pub(crate) fn usage(&mut self, mut turn: TokenUsage) {
        if turn.total_tokens == 0 {
            turn.total_tokens = turn.prompt_tokens + turn.completion_tokens;
        }
        if turn.cost.is_some() && turn.cost_status.is_none() {
            turn.cost_status = Some(CostStatus::Available);
        }
        self.total.add(&turn);
        let total = self.total;
        self.push(AgentEvent::Usage { turn, total });
    }

    pub(crate) fn error(&mut self, message: impl Into<String>) {
        self.error_with(message, false);
    }

    pub(crate) fn error_with(&mut self, message: impl Into<String>, retryable: bool) {
        self.errored = true;
        self.push(AgentEvent::Error {
            message: message.into(),
            retryable,
        });
    }

    pub(crate) fn raw(&mut self, value: Value) {
        if self.options.emit_raw {
            self.push(AgentEvent::Raw {
                source: self.options.backend.clone(),
                value,
            });
        }
    }

    pub(crate) fn raw_frame(&mut self, frame: Frame) {
        match frame {
            Frame::Json(v) => self.raw(v),
            Frame::Text(t) => self.raw(Value::String(t)),
        }
    }
}

/// Reads a non-negative integer field.
pub(crate) fn uint(v: &Value, key: &str) -> u64 {
    v.get(key).and_then(Value::as_u64).unwrap_or(0)
}

/// Reads a string field.
pub(crate) fn str_of<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str)
}

/// Text from a string, a list of `{type: text}` blocks, or anything else as
/// JSON.
pub(crate) fn text_of(v: &Value) -> String {
    match v {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        Value::Array(items) => items
            .iter()
            .map(|c| match (str_of(c, "type"), str_of(c, "text")) {
                (Some("text"), Some(t)) => t.to_owned(),
                _ => c.to_string(),
            })
            .collect::<Vec<_>>()
            .join("\n"),
        other => other.to_string(),
    }
}

/// A message from an error that may be a string or `{message}`.
pub(crate) fn error_message(v: Option<&Value>, fallback: &str) -> String {
    match v {
        Some(Value::String(s)) if !s.is_empty() => s.clone(),
        Some(v @ Value::Object(_)) => str_of(v, "message")
            .or_else(|| v.get("data").and_then(|d| str_of(d, "message")))
            .map_or_else(|| v.to_string(), str::to_owned),
        _ => fallback.to_owned(),
    }
}

/// Ids already handled, for formats that repeat themselves.
#[derive(Debug, Default)]
pub(crate) struct Seen(HashSet<String>);

impl Seen {
    /// True the first time `id` is seen.
    pub(crate) fn first(&mut self, id: &str) -> bool {
        self.0.insert(id.to_owned())
    }

    pub(crate) fn has(&self, id: &str) -> bool {
        self.0.contains(id)
    }
}
