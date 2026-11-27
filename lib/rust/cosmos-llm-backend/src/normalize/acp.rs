//! ACP `session/update` notifications to our events.
//!
//! [`AcpStream`] is driven two ways: by the live client in [`crate::acp`],
//! which calls its methods as messages arrive and adds the approval events,
//! and as a [`Normalizer`] over a recorded agent's stdout, one JSON-RPC
//! message per frame.
//!
//! A whole `session/prompt` is one turn. Tool calls follow the loop's order:
//! `ToolCallStarted`, `ToolCallReady` once `rawInput` is known, the approval
//! events when the agent asks, `ToolStarted` when its status turns
//! `in_progress` (or `ToolInFlight` if the input is still unknown), and
//! `ToolFinished` when it is `completed` or `failed`. A call the agent never
//! closes is closed when the turn ends, with an error outcome whose
//! `display` says `host_synthesized`.

use std::collections::HashMap;

use cosmos_llm_tool::{
    AgentEvent, ApprovalRequest, Decision, TokenUsage, ToolHints, ToolOutcome, TurnStop,
};
use serde_json::{json, Map, Value};

use super::{str_of, text_of, uint, Emitter, NormalizeOptions, Normalizer};
use crate::framer::Frame;

/// Kinds that only read.
const READ_ONLY_KINDS: &[&str] = &["read", "search", "think", "fetch"];
/// Kinds that can destroy or overwrite data.
const DESTRUCTIVE_KINDS: &[&str] = &["edit", "delete", "move", "execute"];

/// What is known about one tool call, merged across updates.
#[derive(Debug, Default, Clone)]
struct AcpCall {
    kind: String,
    title: Option<String>,
    status: Option<String>,
    input: Option<Value>,
    content: Option<Value>,
    raw_output: Option<Value>,
    locations: Option<Value>,
    /// Our approver denied it, with this tool result.
    denied: Option<String>,
}

/// How [`AcpStream::close_rows`] closes calls left open.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Close {
    /// The turn ended and the agent never reported a result.
    Unreported,
    /// The run was interrupted.
    Interrupted,
}

/// ACP updates, tool rows and the prompt's end.
pub(crate) struct AcpStream {
    out: Emitter,
    calls: HashMap<String, AcpCall>,
    order: Vec<String>,
    unnamed: u32,
}

impl AcpStream {
    pub(crate) fn new(options: NormalizeOptions) -> Self {
        Self::from_emitter(Emitter::new(options))
    }

    pub(super) fn from_emitter(out: Emitter) -> Self {
        Self {
            out,
            calls: HashMap::new(),
            order: Vec::new(),
            unnamed: 0,
        }
    }

    /// The events produced since the last call.
    pub(crate) fn take(&mut self) -> Vec<AgentEvent> {
        self.out.take()
    }

    pub(crate) fn backend(&self) -> &str {
        &self.out.options.backend
    }

    pub(crate) fn set_session_id(&mut self, id: &str) {
        self.out.session_id = Some(id.to_owned());
    }

    pub(crate) fn session_id(&self) -> Option<&str> {
        self.out.session_id.as_deref()
    }

    pub(crate) fn ended(&self) -> bool {
        self.out.ended
    }

    pub(crate) fn errored(&self) -> bool {
        self.out.errored
    }

    /// The prompt was sent: the turn starts.
    pub(crate) fn begin_prompt(&mut self) {
        self.out.begin_turn();
    }

    /// One `session/update` payload (the `update` object).
    pub(crate) fn update(&mut self, update: &Value) {
        match str_of(update, "sessionUpdate") {
            Some("agent_message_chunk") => match block_text(update.get("content")) {
                Some(t) => self.out.text(&t),
                None => self.out.raw(update.clone()),
            },
            Some("agent_thought_chunk") => match block_text(update.get("content")) {
                Some(t) => self.out.thinking(&t),
                None => self.out.raw(update.clone()),
            },
            Some("tool_call" | "tool_call_update") => {
                if self.merge(update).is_none() {
                    self.out.raw(update.clone());
                }
            }
            _ => self.out.raw(update.clone()),
        }
    }

    /// Merges a `tool_call` or `tool_call_update` and sends what changed.
    /// Returns the call's id.
    fn merge(&mut self, u: &Value) -> Option<String> {
        let id = str_of(u, "toolCallId")?.to_owned();
        if !self.calls.contains_key(&id) {
            self.order.push(id.clone());
        }
        let call = self.calls.entry(id.clone()).or_default();
        if call.kind.is_empty() {
            call.kind = str_of(u, "kind").unwrap_or("other").to_owned();
        }
        let present = |key: &str| u.get(key).filter(|v| !v.is_null()).cloned();
        if let Some(t) = str_of(u, "title") {
            call.title = Some(t.to_owned());
        }
        if let Some(s) = str_of(u, "status") {
            call.status = Some(s.to_owned());
        }
        if let Some(v) = present("rawInput") {
            call.input = Some(v);
        }
        if let Some(v) = present("content") {
            call.content = Some(v);
        }
        if let Some(v) = present("rawOutput") {
            call.raw_output = Some(v);
        }
        if let Some(v) = present("locations") {
            call.locations = Some(v);
        }
        self.sync(&id);
        Some(id)
    }

    fn sync(&mut self, id: &str) {
        let Some(call) = self.calls.get(id).cloned() else {
            return;
        };
        let kind = call.kind.as_str();
        self.out.tool_started(id, kind);
        if let Some(input) = &call.input {
            self.out.tool_ready_waiting(id, kind, input.clone());
        }
        match call.status.as_deref() {
            Some("in_progress") => self.out.tool_running(id, kind),
            Some("completed" | "failed") => {
                self.ready(id, &call);
                if call.denied.is_none() {
                    self.out.tool_running(id, kind);
                }
                self.out.tool_finished(id, outcome(&call));
            }
            _ => {}
        }
    }

    /// Sends `ToolCallReady` with whatever input is known.
    fn ready(&mut self, id: &str, call: &AcpCall) {
        let input = call.input.clone().unwrap_or_else(|| json!({}));
        self.out.tool_ready_waiting(id, &call.kind, input);
    }

    /// A `session/request_permission`'s `toolCall`: merges it, sends the
    /// call's events, and builds the request for our approver.
    pub(crate) fn permission(&mut self, tool_call: &Value) -> ApprovalRequest {
        let id = match self.merge(tool_call) {
            Some(id) => id,
            None => {
                self.unnamed += 1;
                let id = format!("acp-permission-{}", self.unnamed);
                let mut with_id = tool_call.clone();
                if let Value::Object(m) = &mut with_id {
                    m.insert("toolCallId".into(), Value::String(id.clone()));
                } else {
                    with_id = json!({"toolCallId": id});
                }
                self.merge(&with_id);
                id
            }
        };
        let call = self.calls[&id].clone();
        self.ready(&id, &call);

        let kind = call.kind.as_str();
        let input = call.input.clone().unwrap_or_else(|| json!({}));
        let mut req =
            ApprovalRequest::new(id, self.out.name(kind), input).with_origin(self.out.origin(kind));
        let mut preview = Map::new();
        if let Some(t) = &call.title {
            preview.insert("title".into(), Value::String(t.clone()));
        }
        preview.insert("kind".into(), Value::String(call.kind.clone()));
        if let Some(l) = &call.locations {
            preview.insert("locations".into(), l.clone());
        }
        if let Some(c) = &call.content {
            preview.insert("content".into(), c.clone());
        }
        req.preview = Some(Value::Object(preview));
        req.hints = ToolHints::new()
            .read_only(READ_ONLY_KINDS.contains(&kind))
            .destructive(DESTRUCTIVE_KINDS.contains(&kind))
            .paths(location_paths(call.locations.as_ref()));
        req
    }

    pub(crate) fn approval_requested(&mut self, request: ApprovalRequest) {
        self.out.push(AgentEvent::ApprovalRequested { request });
    }

    pub(crate) fn approval_resolved(&mut self, call_id: &str, decision: Decision) {
        self.out.push(AgentEvent::ApprovalResolved {
            call_id: call_id.into(),
            decision,
        });
    }

    /// Our approver denied the call; `result` is what a synthesized close
    /// reports if the agent never closes it.
    pub(crate) fn denied(&mut self, call_id: &str, result: String) {
        if let Some(c) = self.calls.get_mut(call_id) {
            c.denied = Some(result);
        }
    }

    /// The `session/prompt` result: closes open rows, sends usage, ends the
    /// turn. `stop` overrides the agent's `stopReason`.
    pub(crate) fn prompt_finished(&mut self, result: &Value, stop: Option<TurnStop>) {
        let stop = stop.unwrap_or_else(|| stop_of(str_of(result, "stopReason")));
        let close = if stop == TurnStop::Interrupted {
            Close::Interrupted
        } else {
            Close::Unreported
        };
        self.close_rows(close);
        if let Some(u) = result.get("usage").filter(|u| u.is_object()) {
            self.out.usage(usage_of(u));
        }
        self.out.ensure_turn();
        self.out.close_turn(stop);
        self.out.ended = true;
    }

    /// The run was interrupted: closes rows and ends the turn.
    pub(crate) fn interrupt(&mut self) {
        self.close_rows(Close::Interrupted);
        self.out.interrupt();
    }

    /// The run failed: closes rows and sends an `Error`.
    pub(crate) fn fail(&mut self, message: impl Into<String>, retryable: bool) {
        self.close_rows(Close::Unreported);
        self.out.error_with(message, retryable);
    }

    pub(crate) fn raw(&mut self, value: Value) {
        self.out.raw(value);
    }

    /// Closes every call that was shown and has no result.
    pub(crate) fn close_rows(&mut self, how: Close) {
        for id in self.order.clone() {
            let Some((_, finished)) = self.out.call_state(&id) else {
                continue;
            };
            if finished {
                continue;
            }
            let call = self.calls[&id].clone();
            self.ready(&id, &call);
            let (text, reason) = match (&call.denied, how) {
                (Some(denied), _) => (denied.clone(), "denied"),
                (None, Close::Interrupted) => (ToolOutcome::interrupted().as_text(), "interrupted"),
                (None, Close::Unreported) => (
                    format!(
                        "{} never reported a result for this call",
                        self.out.options.backend
                    ),
                    "unreported",
                ),
            };
            let result = ToolOutcome::error(text)
                .with_display(json!({"host_synthesized": true, "reason": reason}));
            self.out.tool_finished(&id, result);
        }
    }
}

impl Normalizer for AcpStream {
    fn feed(&mut self, frame: Frame) -> Vec<AgentEvent> {
        match frame {
            Frame::Json(v) => {
                match str_of(&v, "method") {
                    Some("session/update") => {
                        let params = v.get("params").cloned().unwrap_or(Value::Null);
                        match params.get("update") {
                            Some(u) => self.update(u),
                            None => self.raw(v),
                        }
                    }
                    Some("session/request_permission") => {
                        if let Some(tc) = v.get("params").and_then(|p| p.get("toolCall")) {
                            let tc = tc.clone();
                            self.merge(&tc);
                        }
                        self.raw(v);
                    }
                    Some(_) => self.raw(v),
                    None => match v.get("result") {
                        Some(r) if r.get("stopReason").is_some() => {
                            let r = r.clone();
                            self.prompt_finished(&r, None);
                        }
                        Some(r) => {
                            if let Some(id) = str_of(r, "sessionId") {
                                let id = id.to_owned();
                                self.set_session_id(&id);
                            }
                            self.raw(v);
                        }
                        // Error responses may be expected (an unsupported
                        // method the client falls back from), so a replay
                        // cannot tell a failure from one.
                        None => self.raw(v),
                    },
                }
            }
            text @ Frame::Text(_) => self.out.raw_frame(text),
        }
        self.out.take()
    }

    fn finish(&mut self) -> Vec<AgentEvent> {
        self.close_rows(Close::Unreported);
        self.out.close_turn(TurnStop::EndTurn);
        self.out.take()
    }

    fn interrupt(&mut self) -> Vec<AgentEvent> {
        AcpStream::interrupt(self);
        self.out.take()
    }

    fn session_id(&self) -> Option<&str> {
        AcpStream::session_id(self)
    }

    fn ended(&self) -> bool {
        self.out.ended
    }

    fn errored(&self) -> bool {
        self.out.errored
    }
}

/// The text of a content block, when it is text.
fn block_text(block: Option<&Value>) -> Option<String> {
    let b = block?;
    match str_of(b, "type") {
        Some("text") => str_of(b, "text").map(str::to_owned),
        _ => None,
    }
}

fn location_paths(locations: Option<&Value>) -> Vec<String> {
    locations
        .and_then(Value::as_array)
        .map(|ls| {
            ls.iter()
                .filter_map(|l| str_of(l, "path").map(str::to_owned))
                .collect()
        })
        .unwrap_or_default()
}

/// An ACP `stopReason` as ours.
fn stop_of(reason: Option<&str>) -> TurnStop {
    match reason {
        Some("cancelled") => TurnStop::Interrupted,
        Some("max_turn_requests") => TurnStop::Steps,
        // `max_tokens` and `refusal` end the turn like `end_turn`.
        _ => TurnStop::EndTurn,
    }
}

/// ACP's (unstable) prompt-response `usage`.
fn usage_of(u: &Value) -> TokenUsage {
    let read = uint(u, "cachedReadTokens");
    let write = uint(u, "cachedWriteTokens");
    TokenUsage {
        prompt_tokens: uint(u, "inputTokens"),
        completion_tokens: uint(u, "outputTokens"),
        total_tokens: uint(u, "totalTokens"),
        cache_read_tokens: read,
        cache_write_tokens: write,
        reasoning_tokens: uint(u, "thoughtTokens"),
        steps: 1,
        ..TokenUsage::default()
    }
}

/// A finished call's result.
fn outcome(call: &AcpCall) -> ToolOutcome {
    let mut parts = Vec::new();
    for item in call
        .content
        .as_ref()
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        match str_of(item, "type") {
            Some("content") => {
                if let Some(b) = item.get("content") {
                    parts.push(block_text(Some(b)).unwrap_or_else(|| b.to_string()));
                }
            }
            Some("diff") => parts.push(format!("diff {}", str_of(item, "path").unwrap_or("?"))),
            Some("terminal") => parts.push(format!(
                "terminal {}",
                str_of(item, "terminalId").unwrap_or("?")
            )),
            _ => parts.push(item.to_string()),
        }
    }
    let mut text = parts.join("\n");
    if text.is_empty() {
        if let Some(out) = &call.raw_output {
            text = text_of(out);
        }
    }
    let failed = call.status.as_deref() == Some("failed");
    if failed && text.is_empty() {
        if let Some(d) = &call.denied {
            text = d.clone();
        }
    }

    let mut display = Map::new();
    if let Some(t) = &call.title {
        display.insert("title".into(), Value::String(t.clone()));
    }
    display.insert("kind".into(), Value::String(call.kind.clone()));
    for (key, v) in [
        ("content", &call.content),
        ("raw_output", &call.raw_output),
        ("locations", &call.locations),
    ] {
        if let Some(v) = v {
            display.insert(key.into(), v.clone());
        }
    }
    let result = if failed {
        ToolOutcome::error(text)
    } else {
        ToolOutcome::text(text)
    };
    result.with_display(Value::Object(display))
}

#[cfg(test)]
mod tests {
    use super::*;
    use cosmos_llm_tool::ToolOrigin;

    fn stream() -> AcpStream {
        AcpStream::new(NormalizeOptions::new("fake"))
    }

    fn note(update: Value) -> Frame {
        Frame::Json(json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": "s1", "update": update}
        }))
    }

    #[test]
    fn chunks_and_a_tool_call_in_loop_order() {
        let mut s = stream();
        let mut events = s.feed(Frame::Json(
            json!({"jsonrpc": "2.0", "id": 1, "result": {"sessionId": "s1"}}),
        ));
        events.extend(s.feed(note(json!({
            "sessionUpdate": "agent_thought_chunk",
            "content": {"type": "text", "text": "hmm"}
        }))));
        events.extend(s.feed(note(json!({
            "sessionUpdate": "tool_call", "toolCallId": "t1", "title": "List",
            "kind": "execute", "status": "pending", "rawInput": {"command": "ls"}
        }))));
        events.extend(s.feed(note(json!({
            "sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "in_progress"
        }))));
        events.extend(s.feed(note(json!({
            "sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text": "a.txt"}}]
        }))));
        events.extend(s.feed(note(json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "Done"}
        }))));
        events.extend(s.feed(Frame::Json(json!({
            "jsonrpc": "2.0", "id": 2,
            "result": {"stopReason": "end_turn", "usage": {"inputTokens": 10, "outputTokens": 4, "totalTokens": 14}}
        }))));
        assert_eq!(s.session_id(), Some("s1"));
        assert!(Normalizer::ended(&s));

        let kinds: Vec<&str> = events
            .iter()
            .map(|e| match e {
                AgentEvent::TurnStarted { .. } => "turn_started",
                AgentEvent::ThinkingDelta { .. } => "thinking",
                AgentEvent::ToolCallStarted { .. } => "call_started",
                AgentEvent::ToolCallReady { .. } => "call_ready",
                AgentEvent::ToolStarted { .. } => "tool_started",
                AgentEvent::ToolFinished { .. } => "tool_finished",
                AgentEvent::TextDelta { .. } => "text",
                AgentEvent::Usage { .. } => "usage",
                AgentEvent::TurnFinished { .. } => "turn_finished",
                other => panic!("unexpected {other:?}"),
            })
            .collect();
        assert_eq!(
            kinds,
            [
                "turn_started",
                "thinking",
                "call_started",
                "call_ready",
                "tool_started",
                "tool_finished",
                "text",
                "usage",
                "turn_finished"
            ]
        );
        assert!(matches!(
            &events[2],
            AgentEvent::ToolCallStarted { name, origin, .. }
                if name == "bash" && *origin == ToolOrigin::backend("fake", "execute")
        ));
        match &events[5] {
            AgentEvent::ToolFinished { result, .. } => {
                assert_eq!(result.as_text(), "a.txt");
                assert!(!result.is_error);
            }
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn an_unclosed_call_is_closed_by_the_host_at_turn_end() {
        let mut s = stream();
        s.begin_prompt();
        s.update(&json!({
            "sessionUpdate": "tool_call", "toolCallId": "t1", "kind": "read",
            "status": "in_progress"
        }));
        s.prompt_finished(&json!({"stopReason": "end_turn"}), None);
        let events = s.take();
        // No input was ever reported: in flight, then ready, then closed.
        assert!(matches!(&events[2], AgentEvent::ToolInFlight { call_id, .. } if call_id == "t1"));
        assert!(
            matches!(&events[3], AgentEvent::ToolCallReady { input, .. } if *input == json!({}))
        );
        match &events[4] {
            AgentEvent::ToolFinished { call_id, result } => {
                assert_eq!(call_id, "t1");
                assert!(result.is_error);
                assert_eq!(result.display.as_ref().unwrap()["host_synthesized"], true);
            }
            other => panic!("{other:?}"),
        }
        assert_eq!(
            events.last(),
            Some(&AgentEvent::TurnFinished {
                turn: 1,
                stop: TurnStop::EndTurn
            })
        );
    }

    #[test]
    fn a_permission_request_becomes_an_approval_request() {
        let mut s = stream();
        s.begin_prompt();
        let req = s.permission(&json!({
            "toolCallId": "t9", "title": "Edit main.rs", "kind": "edit",
            "rawInput": {"path": "/src/main.rs"},
            "locations": [{"path": "/src/main.rs", "line": 3}]
        }));
        assert_eq!(req.call_id, "t9");
        assert_eq!(req.tool, "edit");
        assert!(req.hints.destructive);
        assert_eq!(req.hints.paths, [std::path::PathBuf::from("/src/main.rs")]);
        assert_eq!(req.preview.as_ref().unwrap()["title"], "Edit main.rs");
        assert_eq!(req.origin, ToolOrigin::backend("fake", "edit"));
        let events = s.take();
        assert!(matches!(&events[1], AgentEvent::ToolCallStarted { .. }));
        assert!(matches!(&events[2], AgentEvent::ToolCallReady { .. }));
        assert_eq!(events.len(), 3);
    }

    #[test]
    fn interrupting_closes_rows_as_interrupted() {
        let mut s = stream();
        s.begin_prompt();
        s.update(&json!({
            "sessionUpdate": "tool_call", "toolCallId": "t1", "kind": "execute",
            "status": "in_progress", "rawInput": {}
        }));
        s.interrupt();
        let events = s.take();
        match &events[events.len() - 2] {
            AgentEvent::ToolFinished { result, .. } => {
                assert_eq!(result.as_text(), ToolOutcome::interrupted().as_text());
            }
            other => panic!("{other:?}"),
        }
        assert_eq!(
            events.last(),
            Some(&AgentEvent::TurnFinished {
                turn: 1,
                stop: TurnStop::Interrupted
            })
        );
    }
}
