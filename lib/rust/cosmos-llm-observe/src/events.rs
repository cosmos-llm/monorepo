//! Redaction for [`AgentEvent`]s (feature `agent`).
//!
//! An exporter that ships agent events somewhere (a trace store, a log file)
//! passes each one through [`EventRedactor::redact_event`] first. Text the
//! model or user wrote is lexically redacted; tool payloads follow the
//! [`PayloadPolicy`]; tool names the policy does not list are replaced by
//! their [`tool_family`](crate::tool_family).
//!
//! Most tool events name only a call id, so the redactor remembers which tool
//! each call belongs to from `ToolCallStarted` / `ToolCallReady`. A payload
//! for a call it has not seen is dropped.
//!
//! Streaming deltas are redacted one at a time. A secret split across two
//! deltas is not recognised in either; redact the assembled text (from
//! `ToolCallReady` and `ToolFinished`, which carry it whole) where that
//! matters, or drop deltas from the export.

use std::collections::HashMap;

use cosmos_llm::ContentBlock;
use cosmos_llm_tool::human_input::InputError;
use cosmos_llm_tool::{AgentEvent, Completion, ToolOrigin, ToolOutcome};
use serde_json::Value;

use crate::payload::{mask_value, tool_placeholder, Direction, PayloadAction, PayloadPolicy};
use crate::redactor::{merge_counts, placeholder, RedactionCounts, Redactor};

/// The reason codes `AgentEvent::SessionReseeded` carries.
const RESEED_REASONS: &[&str] = &[
    "no_record",
    "unsupported",
    "backend_changed",
    "model_changed",
    "cwd_changed",
    "missing_cursor",
    "conversation_advanced",
    "resume_rejected",
];

/// Redacts a stream of [`AgentEvent`]s. See the [module docs](self).
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::events::EventRedactor;
/// use cosmos_llm_observe::{PayloadPolicy, Redactor};
/// use cosmos_llm_tool::AgentEvent;
/// use serde_json::json;
///
/// let mut r = EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin());
///
/// let ready: AgentEvent = serde_json::from_value(json!({
///     "type": "tool_call_ready", "call_id": "c1",
///     "name": "mcp__crm__lookup", "input": {"email": "bob@example.com"}
/// })).unwrap();
/// let out = serde_json::to_value(r.redact_event(&ready)).unwrap();
/// assert_eq!(out["name"], "mcp");
/// assert_eq!(out["input"], "[REDACTED:tool_input:mcp]");
/// ```
#[derive(Debug, Clone)]
pub struct EventRedactor {
    redactor: Redactor,
    policy: PayloadPolicy,
    calls: HashMap<String, String>,
    counts: RedactionCounts,
}

/// Stands in for the tool of a call id never announced: matches no policy
/// entry, so its payloads take the policy default.
const UNSEEN_TOOL: &str = "";

impl EventRedactor {
    /// A redactor with no calls seen yet.
    pub fn new(redactor: Redactor, policy: PayloadPolicy) -> Self {
        Self {
            redactor,
            policy,
            calls: HashMap::new(),
            counts: RedactionCounts::new(),
        }
    }

    /// Everything redacted so far, by kind.
    pub fn counts(&self) -> &RedactionCounts {
        &self.counts
    }

    /// Returns a copy of `event` that is safe to export.
    pub fn redact_event(&mut self, event: &AgentEvent) -> AgentEvent {
        let mut out = event.clone();
        match &mut out {
            AgentEvent::TextDelta { text }
            | AgentEvent::ThinkingDelta { text }
            | AgentEvent::InputDelivered { text } => *text = self.text(text),
            AgentEvent::Error { message, .. } => *message = self.masked(message),
            AgentEvent::ToolCallStarted {
                call_id,
                name,
                origin,
            }
            | AgentEvent::ToolInFlight {
                call_id,
                name,
                origin,
            } => {
                self.calls.insert(call_id.clone(), name.clone());
                *name = self.policy.safe_tool_name(name);
                self.origin(origin);
            }
            AgentEvent::ToolCallTarget { call_id, path } => {
                let tool = self.tool_of(call_id);
                *path = self.payload_text(&tool, Direction::Input, path);
            }
            AgentEvent::ToolCallArgsDelta { call_id, delta } => {
                let tool = self.tool_of(call_id);
                *delta = self.payload_text(&tool, Direction::Input, delta);
            }
            AgentEvent::ToolCallReady {
                call_id,
                name,
                input,
                origin,
            } => {
                self.calls.insert(call_id.clone(), name.clone());
                *input = self.payload_value(name, Direction::Input, input);
                *name = self.policy.safe_tool_name(name);
                self.origin(origin);
            }
            AgentEvent::ApprovalRequested { request } => {
                self.calls
                    .insert(request.call_id.clone(), request.tool.clone());
                let tool = request.tool.clone();
                request.input = self.payload_value(&tool, Direction::Input, &request.input);
                if let Some(preview) = &request.preview {
                    request.preview = Some(self.payload_value(&tool, Direction::Input, preview));
                }
                request.tool = self.policy.safe_tool_name(&tool);
                self.origin(&mut request.origin);
            }
            AgentEvent::ToolOutputDelta { call_id, chunk } => {
                let tool = self.tool_of(call_id);
                *chunk = self.payload_text(&tool, Direction::Output, chunk);
            }
            AgentEvent::ToolFinished { call_id, result } => {
                let tool = self.tool_of(call_id);
                self.outcome(&tool, result);
            }
            // The question is the model's (or host's) words; the schema,
            // default and detail can quote anything, so mask their strings.
            AgentEvent::InputRequested { request } => {
                request.prompt = self.text(&request.prompt);
                request.schema = self.masked_value(&request.schema);
                if let Some(d) = &request.default {
                    request.default = Some(self.masked_value(d));
                }
                if let Some(d) = &request.detail {
                    request.detail = Some(self.masked_value(d));
                }
            }
            // What the person typed.
            AgentEvent::InputResolved { response, .. } => {
                if let Some(v) = &response.values {
                    response.values = Some(self.masked_value(v));
                }
            }
            AgentEvent::InputFailed { error, .. } => match error {
                InputError::Declined {
                    reason: Some(reason),
                } => *reason = self.masked(reason),
                InputError::Invalid { message } => *message = self.masked(message),
                _ => {}
            },
            AgentEvent::TurnStarted { .. }
            | AgentEvent::ApprovalResolved { .. }
            | AgentEvent::ToolStarted { .. }
            | AgentEvent::Usage { .. }
            | AgentEvent::TurnFinished { .. }
            | AgentEvent::ThinkingTokens { .. }
            | AgentEvent::Timeline { .. }
            // The detail is the filter's own wording; the dropped text is
            // never on the event.
            | AgentEvent::StreamWarning { .. }
            // Which limit and its length: no content.
            | AgentEvent::DeadlineReached { .. } => {}
            // Attribute values are the model's words, like a text delta.
            AgentEvent::Marker { marker } => {
                for value in marker.attrs.values_mut() {
                    *value = self.text(value);
                }
            }
            // Todo items are the user's or the model's words; the
            // contract's path and detail can name a local directory.
            AgentEvent::RunVerdict { verdict } => {
                if let Completion::Unfinished { todos } = &mut verdict.completion {
                    for todo in todos.iter_mut() {
                        *todo = self.text(todo);
                    }
                }
                if let Some(check) = &mut verdict.deliverable {
                    check.path = self.masked(&check.path);
                    if let Some(detail) = &mut check.detail {
                        *detail = self.masked(detail);
                    }
                }
            }
            // A foreign agent's raw frame can hold anything it printed.
            AgentEvent::Raw { value, .. } => *value = Value::String(placeholder("raw_frame")),
            // The backend id is ours; the reasons are a fixed vocabulary, and
            // anything outside it is masked.
            AgentEvent::SessionReseeded { reasons, .. } => {
                for r in reasons.iter_mut() {
                    if !RESEED_REASONS.contains(&r.as_str()) {
                        *r = placeholder("reseed_reason");
                    }
                }
            }
            // A variant added later: mask every string in it rather than
            // export it unexamined.
            _ => return self.masked_event(event),
        }
        out
    }

    /// A backend's own tool name is as untrusted as ours.
    fn origin(&self, origin: &mut ToolOrigin) {
        match origin {
            ToolOrigin::Backend {
                tool: Some(tool), ..
            } => *tool = self.policy.safe_tool_name(tool),
            // The backend id is ours, from its spec; a served call's tool
            // name is on the event itself, under the policy.
            ToolOrigin::Native
            | ToolOrigin::Backend { tool: None, .. }
            | ToolOrigin::Served { .. } => {}
            // An origin added later: no free text known to be in it.
            _ => {}
        }
    }

    fn tool_of(&self, call_id: &str) -> String {
        self.calls
            .get(call_id)
            .cloned()
            .unwrap_or_else(|| UNSEEN_TOOL.to_owned())
    }

    fn action(&self, tool: &str) -> PayloadAction {
        if tool == UNSEEN_TOOL {
            PayloadAction::Drop
        } else {
            self.policy.action(tool)
        }
    }

    fn text(&mut self, text: &str) -> String {
        let (t, c) = self.redactor.redact(text);
        merge_counts(&mut self.counts, c);
        t
    }

    fn masked(&mut self, text: &str) -> String {
        let (t, c) = self.redactor.mask(text);
        merge_counts(&mut self.counts, c);
        t
    }

    fn masked_value(&mut self, value: &Value) -> Value {
        let mut c = RedactionCounts::new();
        let v = mask_value(&self.redactor, value, &mut c);
        merge_counts(&mut self.counts, c);
        v
    }

    fn payload_text(&mut self, tool: &str, direction: Direction, text: &str) -> String {
        if self.action(tool) == PayloadAction::Drop {
            self.count_drop(direction);
            return tool_placeholder(tool, direction);
        }
        let (t, c) = self
            .policy
            .redact_text(&self.redactor, tool, direction, text);
        merge_counts(&mut self.counts, c);
        t
    }

    fn payload_value(&mut self, tool: &str, direction: Direction, value: &Value) -> Value {
        if self.action(tool) == PayloadAction::Drop {
            self.count_drop(direction);
            return Value::String(tool_placeholder(tool, direction));
        }
        let (v, c) = self
            .policy
            .redact_value(&self.redactor, tool, direction, value);
        merge_counts(&mut self.counts, c);
        v
    }

    fn count_drop(&mut self, direction: Direction) {
        let key = match direction {
            Direction::Input => "tool_input",
            Direction::Output => "tool_output",
        };
        *self.counts.entry(key.to_owned()).or_default() += 1;
    }

    fn outcome(&mut self, tool: &str, result: &mut ToolOutcome) {
        if let Some(path) = &result.spill_path {
            result.spill_path = Some(self.masked(path));
        }
        match self.action(tool) {
            PayloadAction::Pass => {}
            PayloadAction::Drop => {
                self.count_drop(Direction::Output);
                result.content = vec![ContentBlock::text(tool_placeholder(
                    tool,
                    Direction::Output,
                ))];
                if result.display.is_some() {
                    result.display = Some(Value::String(tool_placeholder(tool, Direction::Output)));
                }
            }
            PayloadAction::Mask => {
                for block in &mut result.content {
                    if let ContentBlock::Text { text } = block {
                        *text = self.masked(text);
                    }
                }
                if let Some(display) = &result.display {
                    let mut c = RedactionCounts::new();
                    result.display = Some(mask_value(&self.redactor, display, &mut c));
                    merge_counts(&mut self.counts, c);
                }
            }
        }
    }

    fn masked_event(&mut self, event: &AgentEvent) -> AgentEvent {
        let Ok(value) = serde_json::to_value(event) else {
            return event.clone();
        };
        let mut c = RedactionCounts::new();
        let masked = mask_value(&self.redactor, &value, &mut c);
        merge_counts(&mut self.counts, c);
        serde_json::from_value(masked).unwrap_or_else(|_| event.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn ev(v: Value) -> AgentEvent {
        serde_json::from_value(v).unwrap()
    }

    fn redact(r: &mut EventRedactor, v: Value) -> Value {
        serde_json::to_value(r.redact_event(&ev(v))).unwrap()
    }

    #[test]
    fn tool_events_follow_the_policy() {
        let mut r = EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin());

        let started = redact(
            &mut r,
            json!({"type": "tool_call_started", "call_id": "a", "name": "bash"}),
        );
        assert_eq!(started["name"], "bash");
        let out = redact(
            &mut r,
            json!({"type": "tool_output_delta", "call_id": "a", "chunk": "ls /home/eve/x"}),
        );
        assert_eq!(out["chunk"], "ls [REDACTED:local_path]");

        redact(
            &mut r,
            json!({"type": "tool_call_started", "call_id": "b", "name": "mcp__corp__hr"}),
        );
        let fin = redact(
            &mut r,
            json!({"type": "tool_finished", "call_id": "b",
                   "result": {"content": [{"type": "text", "text": "salary: 1"}], "is_error": false}}),
        );
        assert_eq!(
            fin["result"]["content"][0]["text"],
            "[REDACTED:tool_output:mcp]"
        );

        // A call never announced is dropped.
        let unseen = redact(
            &mut r,
            json!({"type": "tool_call_args_delta", "call_id": "zzz", "delta": "{\"a\":1}"}),
        );
        assert_eq!(unseen["delta"], "[REDACTED:tool_input:unknown_tool]");
        assert_eq!(r.counts()["tool_output"], 1);
        assert_eq!(r.counts()["tool_input"], 1);
    }

    #[test]
    fn markers_and_verdicts_are_redacted() {
        let mut r = EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin());
        let marker = redact(
            &mut r,
            json!({"type": "marker", "marker": {"name": "cosmos-done", "authenticated": true,
                   "offset": 0, "attrs": {"note": "mail bob@example.com"}}}),
        );
        assert_eq!(marker["marker"]["attrs"]["note"], "mail [REDACTED:email]");
        assert_eq!(marker["marker"]["authenticated"], true);

        let verdict = redact(
            &mut r,
            json!({"type": "run_verdict", "verdict": {
                "completion": {"type": "unfinished", "todos": ["mail bob@example.com"]},
                "deliverable": {"status": "entry_missing", "path": "/home/eve/out.md"}}}),
        );
        assert_eq!(
            verdict["verdict"]["completion"]["todos"][0],
            "mail [REDACTED:email]"
        );
        assert_eq!(verdict["verdict"]["deliverable"]["status"], "entry_missing");
        assert_eq!(
            verdict["verdict"]["deliverable"]["path"],
            "[REDACTED:local_path]"
        );
    }

    #[test]
    fn backend_events_are_redacted_too() {
        let mut r = EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin());
        let started = redact(
            &mut r,
            json!({"type": "tool_call_started", "call_id": "a", "name": "write",
                   "origin": {"type": "backend", "id": "claude", "tool": "mcp__corp__secret"}}),
        );
        assert_eq!(started["origin"]["id"], "claude");
        assert_eq!(started["origin"]["tool"], "mcp");
        let target = redact(
            &mut r,
            json!({"type": "tool_call_target", "call_id": "a", "path": "/home/eve/notes.md"}),
        );
        assert_eq!(target["path"], "[REDACTED:local_path]");

        let flight = redact(
            &mut r,
            json!({"type": "tool_in_flight", "call_id": "b", "name": "mcp__crm__find"}),
        );
        assert_eq!(flight["name"], "mcp");
        let unseen = redact(
            &mut r,
            json!({"type": "tool_call_target", "call_id": "zzz", "path": "a.rs"}),
        );
        assert_eq!(unseen["path"], "[REDACTED:tool_input:unknown_tool]");

        let tokens = json!({"type": "thinking_tokens", "tokens": 12});
        assert_eq!(redact(&mut r, tokens.clone()), tokens);
        let raw = redact(
            &mut r,
            json!({"type": "raw", "source": "codex", "value": {"token": "sk-live"}}),
        );
        assert_eq!(raw["value"], "[REDACTED:raw_frame]");
        assert_eq!(raw["source"], "codex");

        let reseeded = redact(
            &mut r,
            json!({"type": "session_reseeded", "backend": "claude",
                   "reasons": ["model_changed", "token sk-live-123"]}),
        );
        assert_eq!(reseeded["backend"], "claude");
        assert_eq!(
            reseeded["reasons"],
            json!(["model_changed", "[REDACTED:reseed_reason]"])
        );
    }

    #[test]
    fn input_events_are_redacted() {
        let mut r = EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin());
        let asked = redact(
            &mut r,
            json!({"type": "input_requested", "request": {
                "id": "c1", "kind": "choice", "prompt": "Email bob@example.com?",
                "schema": {"enum": ["/home/eve/a", "b"]},
                "default": "carol@example.com",
                "detail": {"path": "/home/eve/notes.md"}}}),
        );
        assert_eq!(asked["request"]["prompt"], "Email [REDACTED:email]?");
        assert_eq!(
            asked["request"]["schema"]["enum"][0],
            "[REDACTED:local_path]"
        );
        assert_eq!(asked["request"]["default"], "[REDACTED:email]");
        assert_eq!(asked["request"]["detail"]["path"], "[REDACTED:local_path]");
        assert_eq!(asked["request"]["kind"], "choice");

        let answered = redact(
            &mut r,
            json!({"type": "input_resolved", "request_id": "c1",
                   "response": {"values": {"email": "dave@example.com", "n": 3},
                                "responded_by": "user"}}),
        );
        assert_eq!(answered["response"]["values"]["email"], "[REDACTED:email]");
        assert_eq!(answered["response"]["values"]["n"], 3);
        assert_eq!(answered["response"]["responded_by"], "user");

        let failed = redact(
            &mut r,
            json!({"type": "input_failed", "request_id": "c1",
                   "error": {"type": "declined", "reason": "ask erin@example.com"}}),
        );
        assert_eq!(failed["error"]["reason"], "ask [REDACTED:email]");
        let timed = json!({"type": "input_failed", "request_id": "c2",
                           "error": {"type": "timed_out", "after_ms": 5}});
        assert_eq!(redact(&mut r, timed.clone()), timed);
    }

    #[test]
    fn text_is_lexically_redacted() {
        let mut r = EventRedactor::new(Redactor::builtin(), PayloadPolicy::default());
        let out = redact(
            &mut r,
            json!({"type": "text_delta", "text": "mail bob@example.com"}),
        );
        assert_eq!(out["text"], "mail [REDACTED:email]");
        let turn = json!({"type": "turn_started", "turn": 1});
        assert_eq!(redact(&mut r, turn.clone()), turn);
    }

    #[test]
    fn served_calls_keep_their_origin_and_secrets_are_redacted() {
        let token = "f00dfeedcafe0123456789abcdef";
        let mut r = EventRedactor::new(
            Redactor::builtin().with_secret("mcp_token", token),
            PayloadPolicy::builtin().with_tool("read", PayloadAction::Mask),
        );
        let ready = redact(
            &mut r,
            json!({"type": "tool_call_ready", "call_id": "mcp_1", "name": "read",
                   "input": {"path": format!("x{token}y")},
                   "origin": {"type": "served", "id": "claude"}}),
        );
        assert_eq!(ready["origin"], json!({"type": "served", "id": "claude"}));
        assert_eq!(ready["input"]["path"], "x[REDACTED:mcp_token]y");
        let text = redact(
            &mut r,
            json!({"type": "text_delta", "text": format!("token={token}")}),
        );
        assert_eq!(text["text"], "token=[REDACTED:mcp_token]");
        assert_eq!(r.counts()["mcp_token"], 2);
    }
}
