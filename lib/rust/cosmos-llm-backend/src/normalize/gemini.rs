//! Gemini CLI `--output-format stream-json`.
//!
//! `init` carries the session id, assistant `message` frames are text
//! deltas, `tool_use` and `tool_result` pair by `tool_id`, and one `result`
//! ends the run with its stats.

use cosmos_llm_tool::{TokenUsage, ToolOutcome, TurnStop};
use serde_json::json;

use super::{error_message, str_of, uint, Emitter, Parser};
use crate::framer::Frame;

pub(super) struct Gemini;

impl Parser for Gemini {
    fn frame(&mut self, out: &mut Emitter, frame: Frame) {
        let Frame::Json(v) = frame else {
            return out.raw_frame(frame);
        };
        match str_of(&v, "type") {
            Some("init") => out.session_id = str_of(&v, "session_id").map(str::to_owned),
            Some("message") if str_of(&v, "role") == Some("assistant") => {
                out.text(str_of(&v, "content").unwrap_or_default());
            }
            Some("message") => {}
            Some("tool_use") => {
                let id = str_of(&v, "tool_id").unwrap_or_default();
                let name = str_of(&v, "tool_name").unwrap_or_default();
                let input = v.get("parameters").cloned().unwrap_or(json!({}));
                out.tool_ready(id, name, input);
            }
            Some("tool_result") => {
                let id = str_of(&v, "tool_id").unwrap_or_default();
                let failed = str_of(&v, "status") == Some("error")
                    || v.get("error").is_some_and(|e| !e.is_null());
                let result = if failed {
                    ToolOutcome::error(error_message(v.get("error"), "tool failed"))
                } else {
                    ToolOutcome::text(str_of(&v, "output").unwrap_or_default())
                };
                out.tool_finished(id, result);
            }
            Some("error") if str_of(&v, "severity") == Some("warning") => out.raw(v),
            Some("error") => {
                let e = v.get("message").or_else(|| v.get("error"));
                out.error(error_message(e, "Gemini CLI error"));
            }
            Some("result") => {
                if str_of(&v, "status") == Some("error") {
                    out.error(error_message(v.get("error"), "Gemini CLI error"));
                }
                if let Some(s) = v.get("stats").filter(|s| s.is_object()) {
                    out.ensure_turn();
                    out.usage(TokenUsage {
                        prompt_tokens: uint(s, "input_tokens"),
                        completion_tokens: uint(s, "output_tokens"),
                        total_tokens: uint(s, "total_tokens"),
                        cache_read_tokens: uint(s, "cached"),
                        steps: 1,
                        ..TokenUsage::default()
                    });
                }
                out.close_turn(TurnStop::EndTurn);
                out.ended = true;
            }
            _ => out.raw(v),
        }
    }
}
