//! `pi --mode rpc` events to ours.
//!
//! [`PiStream`] is driven by the live driver in [`crate::pi_rpc`] and, as a
//! [`Normalizer`], over a recorded session's stdout.
//!
//! pi's `turn_start` … `turn_end` is one turn (a model call and the tools it
//! asked for); `turn_end` carries the assistant message's `usage` and
//! `stopReason`. Tool calls stream as `message_update` events
//! (`toolcall_start`, `toolcall_delta`, `toolcall_end`) and run as
//! `tool_execution_start` … `tool_execution_end`. The run is over at
//! `agent_end` (unless it says `willRetry`) or `agent_settled`, never at
//! the `success: true` that only says a prompt was accepted.

use std::collections::HashMap;

use cosmos_llm_tool::{AgentEvent, TokenUsage, ToolOutcome, TurnStop};
use serde_json::{json, Value};

use super::{str_of, text_of, uint, Emitter, NormalizeOptions, Normalizer};
use crate::framer::Frame;

/// pi's events, tool rows and the run's end.
pub(crate) struct PiStream {
    out: Emitter,
    /// Tool call ids by content index, while the model streams them.
    streaming_calls: HashMap<u64, String>,
    order: Vec<String>,
    /// The current assistant message streamed text or thinking.
    streamed: bool,
    interrupted: bool,
    /// A turn's error, sent when the run ends without pi retrying it.
    pending_error: Option<String>,
}

fn usage_of(u: &Value) -> TokenUsage {
    let cost = u
        .get("cost")
        .and_then(|c| c.get("total"))
        .and_then(Value::as_f64);
    TokenUsage {
        prompt_tokens: uint(u, "input"),
        completion_tokens: uint(u, "output"),
        total_tokens: uint(u, "totalTokens"),
        cache_read_tokens: uint(u, "cacheRead"),
        cache_write_tokens: uint(u, "cacheWrite"),
        reasoning_tokens: uint(u, "reasoning"),
        cost,
        steps: 1,
        ..TokenUsage::default()
    }
}

fn stop_of(reason: Option<&str>) -> TurnStop {
    match reason {
        Some("toolUse") => TurnStop::ToolUse,
        Some("aborted") => TurnStop::Interrupted,
        _ => TurnStop::EndTurn,
    }
}

impl PiStream {
    pub(crate) fn new(options: NormalizeOptions) -> Self {
        Self::from_emitter(Emitter::new(options))
    }

    pub(super) fn from_emitter(out: Emitter) -> Self {
        Self {
            out,
            streaming_calls: HashMap::new(),
            order: Vec::new(),
            streamed: false,
            interrupted: false,
            pending_error: None,
        }
    }

    pub(crate) fn take(&mut self) -> Vec<AgentEvent> {
        self.out.take()
    }

    pub(crate) fn backend(&self) -> &str {
        self.out.backend()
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

    pub(crate) fn raw(&mut self, value: Value) {
        self.out.raw(value);
    }

    /// The run was cancelled: the turn pi ends next is an interrupted one.
    pub(crate) fn cancelling(&mut self) {
        self.interrupted = true;
    }

    fn shown(&mut self, id: &str) {
        if !self.order.iter().any(|o| o == id) {
            self.order.push(id.to_owned());
        }
    }

    /// The prompt was accepted but pi handled it without a run (a slash
    /// command): there is nothing more to wait for.
    pub(crate) fn handled(&mut self) {
        self.out.ended = true;
    }

    /// One event.
    pub(crate) fn event(&mut self, v: &Value) {
        match str_of(v, "type").unwrap_or_default() {
            "turn_start" => {
                self.streamed = false;
                self.out.begin_turn();
            }
            "message_start" => {
                if v.get("message").and_then(|m| str_of(m, "role")) == Some("assistant") {
                    self.streamed = false;
                }
            }
            "message_update" => match v.get("assistantMessageEvent") {
                Some(e) => self.update(e),
                None => self.out.raw(v.clone()),
            },
            "message_end" => {
                let Some(m) = v.get("message") else { return };
                if str_of(m, "role") != Some("assistant") || self.streamed {
                    return;
                }
                // A message that never streamed: send it whole.
                for block in m
                    .get("content")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                {
                    match str_of(block, "type") {
                        Some("text") => self.out.text(str_of(block, "text").unwrap_or_default()),
                        Some("thinking") => {
                            self.out
                                .thinking(str_of(block, "thinking").unwrap_or_default());
                        }
                        _ => {}
                    }
                }
            }
            "tool_execution_start" => {
                let id = str_of(v, "toolCallId").unwrap_or_default().to_owned();
                let name = str_of(v, "toolName").unwrap_or("tool").to_owned();
                let args = v.get("args").cloned().unwrap_or_else(|| json!({}));
                self.shown(&id);
                if self.out.call_state(&id).is_some_and(|(ready, _)| ready) {
                    self.out.tool_running(&id, &name);
                } else {
                    self.out.tool_ready(&id, &name, args);
                }
            }
            "tool_execution_end" => {
                let id = str_of(v, "toolCallId").unwrap_or_default().to_owned();
                let result = v.get("result").cloned().unwrap_or(Value::Null);
                let content = result.get("content").cloned().unwrap_or(result);
                let text = text_of(&content);
                let outcome = if v.get("isError").and_then(Value::as_bool) == Some(true) {
                    ToolOutcome::error(text)
                } else {
                    ToolOutcome::text(text)
                };
                self.out.tool_finished(&id, outcome);
            }
            "turn_end" => {
                let m = v.get("message").cloned().unwrap_or(Value::Null);
                if let Some(u) = m.get("usage").filter(|u| u.is_object()) {
                    self.out.ensure_turn();
                    self.out.usage(usage_of(u));
                }
                let reason = str_of(&m, "stopReason");
                if reason == Some("error") {
                    // pi may retry it (`agent_end` says `willRetry`).
                    let message = str_of(&m, "errorMessage").unwrap_or("pi turn failed");
                    self.pending_error = Some(message.to_owned());
                }
                let stop = if self.interrupted {
                    TurnStop::Interrupted
                } else {
                    stop_of(reason)
                };
                self.out.end_turn(stop);
            }
            "agent_end" => {
                if v.get("willRetry").and_then(Value::as_bool) == Some(true) {
                    self.pending_error = None;
                    self.out.raw(v.clone());
                } else {
                    self.settle();
                }
            }
            "agent_settled" => {
                if !self.out.ended {
                    self.settle();
                }
            }
            "auto_retry_end" => {
                if v.get("success").and_then(Value::as_bool) == Some(false) && !self.out.errored {
                    let message = str_of(v, "finalError").unwrap_or("pi gave up retrying");
                    self.out.error_with(message, true);
                } else {
                    self.out.raw(v.clone());
                }
            }
            _ => self.out.raw(v.clone()),
        }
    }

    fn update(&mut self, e: &Value) {
        let index = uint(e, "contentIndex");
        match str_of(e, "type").unwrap_or_default() {
            "text_delta" => {
                self.streamed = true;
                self.out.text(str_of(e, "delta").unwrap_or_default());
            }
            "thinking_delta" => {
                self.streamed = true;
                self.out.thinking(str_of(e, "delta").unwrap_or_default());
            }
            "toolcall_start" => {
                let call = e.get("toolCall");
                let id = str_of(e, "id")
                    .or_else(|| call.and_then(|c| str_of(c, "id")))
                    .unwrap_or_default()
                    .to_owned();
                let name = str_of(e, "toolName")
                    .or_else(|| call.and_then(|c| str_of(c, "name")))
                    .unwrap_or("tool")
                    .to_owned();
                if id.is_empty() {
                    return;
                }
                self.shown(&id);
                self.out.tool_started(&id, &name);
                self.streaming_calls.insert(index, id);
            }
            "toolcall_delta" => {
                if let Some(id) = self.streaming_calls.get(&index).cloned() {
                    self.out
                        .tool_args_delta(&id, str_of(e, "delta").unwrap_or_default());
                }
            }
            "toolcall_end" => {
                let Some(call) = e.get("toolCall") else {
                    return;
                };
                let id = str_of(call, "id").unwrap_or_default().to_owned();
                let name = str_of(call, "name").unwrap_or("tool").to_owned();
                let args = call.get("arguments").cloned().unwrap_or_else(|| json!({}));
                self.streaming_calls.remove(&index);
                self.shown(&id);
                self.out.tool_ready_waiting(&id, &name, args);
            }
            "error" if !self.out.errored => {
                let message = str_of(e, "error")
                    .or_else(|| str_of(e, "reason"))
                    .unwrap_or("pi stream failed")
                    .to_owned();
                let retry = crate::driver::transient(&message);
                self.out.error_with(message, retry);
            }
            _ => self
                .out
                .raw(json!({"type": "message_update", "assistantMessageEvent": e})),
        }
    }

    /// The run is over: closes rows and the turn.
    fn settle(&mut self) {
        self.close_rows();
        if let Some(message) = self.pending_error.take() {
            if !self.out.errored {
                let retry = crate::driver::transient(&message);
                self.out.error_with(message, retry);
            }
        }
        let stop = if self.interrupted {
            TurnStop::Interrupted
        } else {
            TurnStop::EndTurn
        };
        self.out.close_turn(stop);
        self.out.ended = true;
    }

    /// The run was interrupted before pi ended it.
    pub(crate) fn interrupt(&mut self) {
        self.interrupted = true;
        self.close_rows();
        self.out.interrupt();
    }

    /// The run failed: closes rows and sends an `Error`.
    pub(crate) fn fail(&mut self, message: impl Into<String>, retryable: bool) {
        self.close_rows();
        if !self.out.errored {
            self.out.error_with(message, retryable);
        }
    }

    fn close_rows(&mut self) {
        for id in self.order.clone() {
            let Some((_, finished)) = self.out.call_state(&id) else {
                continue;
            };
            if finished {
                continue;
            }
            let (text, reason) = if self.interrupted {
                (ToolOutcome::interrupted().as_text(), "interrupted")
            } else {
                (
                    format!("{} never reported a result for this call", self.backend()),
                    "unreported",
                )
            };
            let result = ToolOutcome::error(text)
                .with_display(json!({"host_synthesized": true, "reason": reason}));
            self.out.tool_finished(&id, result);
        }
    }
}

impl Normalizer for PiStream {
    fn feed(&mut self, frame: Frame) -> Vec<AgentEvent> {
        match frame {
            Frame::Json(v) => match str_of(&v, "type") {
                Some("response") => {
                    if let Some(data) = v.get("data") {
                        if let Some(id) =
                            str_of(data, "sessionFile").or_else(|| str_of(data, "sessionId"))
                        {
                            let id = id.to_owned();
                            self.set_session_id(&id);
                        }
                    }
                    self.out.raw(v);
                }
                _ => self.event(&v),
            },
            text @ Frame::Text(_) => self.out.raw_frame(text),
        }
        self.out.take()
    }

    fn finish(&mut self) -> Vec<AgentEvent> {
        self.close_rows();
        self.out.close_turn(TurnStop::EndTurn);
        self.out.take()
    }

    fn interrupt(&mut self) -> Vec<AgentEvent> {
        PiStream::interrupt(self);
        self.out.take()
    }

    fn session_id(&self) -> Option<&str> {
        PiStream::session_id(self)
    }

    fn ended(&self) -> bool {
        self.out.ended
    }

    fn errored(&self) -> bool {
        self.out.errored
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(lines: Vec<Value>) -> (Vec<AgentEvent>, bool) {
        let mut s = PiStream::new(NormalizeOptions::new("pi"));
        let mut out = Vec::new();
        for l in lines {
            out.extend(s.feed(Frame::Json(l)));
        }
        let ended = Normalizer::ended(&s);
        out.extend(Normalizer::finish(&mut s));
        (out, ended)
    }

    #[test]
    fn a_tool_turn_then_a_text_turn() {
        let call =
            json!({"type": "toolCall", "id": "c1", "name": "bash", "arguments": {"command": "ls"}});
        let usage = json!({"input": 10, "output": 5, "cacheRead": 2, "cacheWrite": 0, "totalTokens": 15, "cost": {"total": 0.01}});
        let (events, ended) = run(vec![
            json!({"type": "agent_start"}),
            json!({"type": "turn_start"}),
            json!({"type": "message_update", "assistantMessageEvent": {"type": "toolcall_start", "contentIndex": 0, "id": "c1", "toolName": "bash"}}),
            json!({"type": "message_update", "assistantMessageEvent": {"type": "toolcall_delta", "contentIndex": 0, "delta": "{\"command\":\"ls\"}"}}),
            json!({"type": "message_update", "assistantMessageEvent": {"type": "toolcall_end", "contentIndex": 0, "toolCall": call}}),
            json!({"type": "tool_execution_start", "toolCallId": "c1", "toolName": "bash", "args": {"command": "ls"}}),
            json!({"type": "tool_execution_end", "toolCallId": "c1", "toolName": "bash", "result": {"content": [{"type": "text", "text": "a.rs"}]}, "isError": false}),
            json!({"type": "turn_end", "message": {"role": "assistant", "usage": usage, "stopReason": "toolUse"}}),
            json!({"type": "turn_start"}),
            json!({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "contentIndex": 0, "delta": "Found a.rs"}}),
            json!({"type": "turn_end", "message": {"role": "assistant", "usage": usage, "stopReason": "stop"}}),
            json!({"type": "agent_end", "messages": []}),
        ]);
        assert!(ended);
        let stops: Vec<TurnStop> = events
            .iter()
            .filter_map(|e| match e {
                AgentEvent::TurnFinished { stop, .. } => Some(*stop),
                _ => None,
            })
            .collect();
        assert_eq!(stops, [TurnStop::ToolUse, TurnStop::EndTurn]);
        assert!(events
            .iter()
            .any(|e| matches!(e, AgentEvent::ToolCallReady { name, .. } if name == "bash")));
        assert!(events
            .iter()
            .any(|e| matches!(e, AgentEvent::ToolStarted { call_id } if call_id == "c1")));
        assert!(events.iter().any(
            |e| matches!(e, AgentEvent::ToolFinished { result, .. } if result.as_text() == "a.rs")
        ));
        assert!(events
            .iter()
            .any(|e| matches!(e, AgentEvent::Usage { total, .. } if total.total_tokens == 30)));
    }

    #[test]
    fn a_retrying_agent_end_is_not_the_end() {
        let (_, ended) = run(vec![
            json!({"type": "turn_start"}),
            json!({"type": "turn_end", "message": {"role": "assistant", "stopReason": "error", "errorMessage": "529 overloaded"}}),
            json!({"type": "agent_end", "willRetry": true}),
        ]);
        assert!(!ended);
    }
}
