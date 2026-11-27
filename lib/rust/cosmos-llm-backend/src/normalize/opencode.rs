//! OpenCode `run --format json`.
//!
//! Each `step_start` … `step_finish` is one model call, so one turn. Every
//! frame carries `sessionID`. A `tool_use` frame arrives when the call has
//! settled and holds both its input and its result.

use cosmos_llm_tool::{TokenUsage, ToolOutcome, TurnStop};
use serde_json::{json, Value};

use super::{error_message, str_of, text_of, uint, Emitter, Parser};
use crate::framer::Frame;

pub(super) struct OpenCode;

impl Parser for OpenCode {
    fn frame(&mut self, out: &mut Emitter, frame: Frame) {
        let Frame::Json(v) = frame else {
            return out.raw_frame(frame);
        };
        if out.session_id.is_none() {
            out.session_id = str_of(&v, "sessionID").map(str::to_owned);
        }
        let part = v.get("part").cloned().unwrap_or(Value::Null);
        match str_of(&v, "type") {
            Some("step_start") => out.begin_turn(),
            Some("text") => out.text(str_of(&part, "text").unwrap_or_default()),
            Some("reasoning") => out.thinking(str_of(&part, "text").unwrap_or_default()),
            Some("tool_use") => {
                let id = str_of(&part, "callID").unwrap_or_default();
                let tool = str_of(&part, "tool").unwrap_or_default();
                let state = part.get("state").cloned().unwrap_or(Value::Null);
                let input = match state.get("input") {
                    Some(Value::String(s)) => {
                        serde_json::from_str(s).unwrap_or_else(|_| Value::String(s.clone()))
                    }
                    Some(i) => i.clone(),
                    None => json!({}),
                };
                out.tool_ready(id, tool, input);
                match str_of(&state, "status") {
                    Some("completed") => {
                        let mut result =
                            ToolOutcome::text(text_of(state.get("output").unwrap_or(&Value::Null)));
                        if let Some(code) = state
                            .get("metadata")
                            .and_then(|m| m.get("exit"))
                            .and_then(Value::as_i64)
                        {
                            result = result.with_display(json!({ "exit_code": code }));
                        }
                        out.tool_finished(id, result);
                    }
                    Some("error") => {
                        let msg = error_message(state.get("error"), "tool failed");
                        out.tool_finished(id, ToolOutcome::error(msg));
                    }
                    _ => {}
                }
            }
            Some("step_finish") => {
                let t = part.get("tokens").cloned().unwrap_or(Value::Null);
                let cache = t.get("cache").cloned().unwrap_or(Value::Null);
                let (read, write) = (uint(&cache, "read"), uint(&cache, "write"));
                out.ensure_turn();
                out.usage(TokenUsage {
                    prompt_tokens: uint(&t, "input") + read + write,
                    completion_tokens: uint(&t, "output") + uint(&t, "reasoning"),
                    cache_read_tokens: read,
                    cache_write_tokens: write,
                    reasoning_tokens: uint(&t, "reasoning"),
                    steps: 1,
                    cost: part.get("cost").and_then(Value::as_f64),
                    ..TokenUsage::default()
                });
                let tool_step = str_of(&part, "reason") == Some("tool-calls");
                out.close_turn(if tool_step {
                    TurnStop::ToolUse
                } else {
                    TurnStop::EndTurn
                });
                out.ended = !tool_step;
            }
            Some("error") => {
                let e = v.get("error").or_else(|| v.get("message"));
                out.error(error_message(e, "OpenCode error"));
            }
            _ => out.raw(v),
        }
    }
}
