//! Claude Code `--output-format stream-json`.
//!
//! - With `--include-partial-messages`, `stream_event` frames carry the
//!   Anthropic streaming events; the `assistant` wrapper repeats each block
//!   when it completes. Text and tool calls already streamed are not sent
//!   twice.
//! - A turn is one assistant message. Its `stop_reason` can arrive on the
//!   `message_delta` event, on the `assistant` wrapper, or only on the final
//!   `result`, depending on the CLI version; the first one wins.
//! - Frames with a non-null `parent_tool_use_id` belong to a sub-agent (the
//!   `Task` tool). They are dropped: a sub-agent's turn ending must not end
//!   the parent's, and its output reaches the parent as the `Task` result.

use std::collections::HashMap;

use cosmos_llm_tool::{TokenUsage, ToolOutcome, TurnStop};
use serde_json::{json, Value};

use super::{error_message, str_of, text_of, uint, Emitter, Parser, Seen};
use crate::framer::Frame;

#[derive(Debug)]
enum Block {
    Text,
    Thinking,
    Tool {
        id: String,
        name: String,
        args: String,
        input: Option<Value>,
    },
    Other,
}

#[derive(Debug, Default)]
pub(super) struct Claude {
    blocks: HashMap<u64, Block>,
    /// The message the open turn belongs to.
    turn_message: Option<String>,
    streamed_text: Seen,
    streamed_thinking: Seen,
    tools_ready: Seen,
    ended_messages: Seen,
}

fn is_subagent(frame: &Value) -> bool {
    match frame.get("parent_tool_use_id") {
        None | Some(Value::Null) => false,
        Some(Value::String(s)) => !s.trim().is_empty(),
        Some(_) => true,
    }
}

fn stop_of(reason: &str) -> TurnStop {
    if reason == "tool_use" {
        TurnStop::ToolUse
    } else {
        TurnStop::EndTurn
    }
}

fn usage_of(u: &Value, cost: Option<f64>) -> TokenUsage {
    let read = uint(u, "cache_read_input_tokens");
    let write = uint(u, "cache_creation_input_tokens");
    TokenUsage {
        prompt_tokens: uint(u, "input_tokens") + read + write,
        completion_tokens: uint(u, "output_tokens"),
        cache_read_tokens: read,
        cache_write_tokens: write,
        steps: 1,
        cost,
        ..TokenUsage::default()
    }
}

impl Claude {
    /// Opens a turn for `message` unless it is the open one.
    fn turn_for(&mut self, out: &mut Emitter, message: Option<&str>) {
        match message {
            Some(m) if out.is_open() && self.turn_message.as_deref() == Some(m) => {}
            Some(m) => {
                out.begin_turn();
                self.turn_message = Some(m.to_owned());
            }
            None => out.ensure_turn(),
        }
    }

    fn end_once(&mut self, out: &mut Emitter, message: Option<&str>, reason: &str) {
        if let Some(m) = message {
            if !self.ended_messages.first(m) {
                return;
            }
        }
        out.end_turn(stop_of(reason));
    }

    fn stream_event(&mut self, out: &mut Emitter, ev: &Value) {
        let message = self.turn_message.clone();
        match str_of(ev, "type") {
            Some("message_start") => {
                let id = ev.get("message").and_then(|m| str_of(m, "id"));
                self.blocks.clear();
                self.turn_for(out, id);
            }
            Some("content_block_start") => {
                out.ensure_turn();
                let index = uint(ev, "index");
                let b = ev.get("content_block").cloned().unwrap_or(Value::Null);
                let block = match str_of(&b, "type") {
                    Some("text") => Block::Text,
                    Some("thinking") => Block::Thinking,
                    Some("tool_use") => {
                        let id = str_of(&b, "id").unwrap_or_default().to_owned();
                        let name = str_of(&b, "name").unwrap_or_default().to_owned();
                        out.tool_started(&id, &name);
                        let input = b
                            .get("input")
                            .filter(|i| i.as_object().is_some_and(|o| !o.is_empty()))
                            .cloned();
                        Block::Tool {
                            id,
                            name,
                            args: String::new(),
                            input,
                        }
                    }
                    _ => Block::Other,
                };
                self.blocks.insert(index, block);
            }
            Some("content_block_delta") => {
                let index = uint(ev, "index");
                let d = ev.get("delta").cloned().unwrap_or(Value::Null);
                match str_of(&d, "type") {
                    Some("text_delta") => {
                        if let Some(m) = &message {
                            self.streamed_text.first(m);
                        }
                        out.text(str_of(&d, "text").unwrap_or_default());
                    }
                    Some("thinking_delta") => {
                        let t = str_of(&d, "thinking").unwrap_or_default();
                        // Empty deltas are common and must not stand in for
                        // the reasoning the wrapper may still carry.
                        if !t.is_empty() {
                            if let Some(m) = &message {
                                self.streamed_thinking.first(m);
                            }
                            out.thinking(t);
                        }
                    }
                    Some("input_json_delta") => {
                        let part = str_of(&d, "partial_json").unwrap_or_default();
                        if let Some(Block::Tool { id, args, .. }) = self.blocks.get_mut(&index) {
                            args.push_str(part);
                            let id = id.clone();
                            out.tool_args_delta(&id, part);
                        }
                    }
                    _ => {}
                }
            }
            Some("content_block_stop") => {
                if let Some(Block::Tool {
                    id,
                    name,
                    args,
                    input,
                }) = self.blocks.remove(&uint(ev, "index"))
                {
                    let parsed = if args.trim().is_empty() {
                        input.or(Some(json!({})))
                    } else {
                        // Malformed streamed JSON: wait for the wrapper.
                        serde_json::from_str(&args).ok()
                    };
                    if let Some(v) = parsed {
                        if self.tools_ready.first(&id) {
                            out.tool_ready(&id, &name, v);
                        }
                    }
                }
            }
            Some("message_delta") => {
                if let Some(reason) = ev.get("delta").and_then(|d| str_of(d, "stop_reason")) {
                    self.end_once(out, message.as_deref(), reason);
                }
            }
            _ => {}
        }
    }

    fn assistant(&mut self, out: &mut Emitter, frame: &Value) {
        let msg = frame.get("message").cloned().unwrap_or(Value::Null);
        let id = str_of(&msg, "id").map(str::to_owned);
        let stale = id.as_deref().is_some_and(|m| self.ended_messages.has(m));
        if !stale {
            self.turn_for(out, id.as_deref());
            let key = id.clone().or_else(|| self.turn_message.clone());
            let text_streamed = key.as_deref().is_some_and(|m| self.streamed_text.has(m));
            let thinking_streamed = key
                .as_deref()
                .is_some_and(|m| self.streamed_thinking.has(m));
            for block in msg
                .get("content")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
            {
                match str_of(block, "type") {
                    Some("tool_use") => {
                        let tid = str_of(block, "id").unwrap_or_default();
                        if self.tools_ready.first(tid) {
                            let name = str_of(block, "name").unwrap_or_default();
                            let input = block.get("input").cloned().unwrap_or(json!({}));
                            out.tool_ready(tid, name, input);
                        }
                    }
                    Some("text") if !text_streamed => {
                        out.text(str_of(block, "text").unwrap_or_default());
                    }
                    Some("thinking") if !thinking_streamed => {
                        out.thinking(str_of(block, "thinking").unwrap_or_default());
                    }
                    _ => {}
                }
            }
        }
        if let Some(reason) = str_of(&msg, "stop_reason") {
            let m = id.or_else(|| self.turn_message.clone());
            self.end_once(out, m.as_deref(), reason);
        }
        if let Some(code) = str_of(frame, "error").filter(|e| !e.trim().is_empty()) {
            let text = text_of(msg.get("content").unwrap_or(&Value::Null));
            out.error(if text.trim().is_empty() {
                code.to_owned()
            } else {
                text
            });
        }
    }

    fn result(&mut self, out: &mut Emitter, frame: &Value) {
        let cost = frame.get("total_cost_usd").and_then(Value::as_f64);
        if let Some(u) = frame.get("usage").filter(|u| u.is_object()) {
            let mut usage = usage_of(u, cost);
            usage.steps = u32::try_from(uint(frame, "num_turns")).unwrap_or(1).max(1);
            out.usage(usage);
        }
        if frame.get("is_error").and_then(Value::as_bool) == Some(true) {
            // Version-stable: a rejected `--resume` fails before any model
            // call, so it reports no turns and no API time. Prose is only a
            // fallback (`ResumeSpec::rejected_patterns`).
            let zero = |k: &str| frame.get(k).and_then(Value::as_u64) == Some(0);
            if zero("num_turns") && zero("duration_api_ms") {
                out.resume_rejected = true;
            }
            let errors: Vec<&str> = frame
                .get("errors")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .filter(|s| !s.is_empty())
                .collect();
            let message = if errors.is_empty() {
                let fallback = format!(
                    "Claude run failed: {}",
                    str_of(frame, "subtype").unwrap_or("error")
                );
                error_message(frame.get("result"), &fallback)
            } else {
                errors.join("\n")
            };
            out.error(message);
        } else {
            out.close_turn(TurnStop::EndTurn);
        }
        out.ended = true;
        self.turn_message = None;
    }
}

impl Parser for Claude {
    fn frame(&mut self, out: &mut Emitter, frame: Frame) {
        let Frame::Json(v) = frame else {
            return out.raw_frame(frame);
        };
        if is_subagent(&v) {
            return out.raw(v);
        }
        match (str_of(&v, "type"), str_of(&v, "subtype")) {
            (Some("system"), Some("init")) => {
                out.session_id = str_of(&v, "session_id").map(str::to_owned);
            }
            (Some("system"), Some("thinking_tokens")) => {
                let n = uint(&v, "estimated_tokens");
                if n > 0 {
                    out.thinking_tokens(n);
                }
            }
            (Some("stream_event"), _) => {
                let ev = v.get("event").cloned().unwrap_or(Value::Null);
                self.stream_event(out, &ev);
            }
            (Some("assistant"), _) => self.assistant(out, &v),
            (Some("user"), _) => {
                let blocks = v
                    .get("message")
                    .and_then(|m| m.get("content"))
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default();
                for b in blocks
                    .iter()
                    .filter(|b| str_of(b, "type") == Some("tool_result"))
                {
                    let id = str_of(b, "tool_use_id").unwrap_or_default();
                    let text = text_of(b.get("content").unwrap_or(&Value::Null));
                    let result = if b.get("is_error").and_then(Value::as_bool) == Some(true) {
                        ToolOutcome::error(text)
                    } else {
                        ToolOutcome::text(text)
                    };
                    out.tool_finished(id, result);
                }
            }
            (Some("result"), _) => self.result(out, &v),
            _ => out.raw(v),
        }
    }
}
