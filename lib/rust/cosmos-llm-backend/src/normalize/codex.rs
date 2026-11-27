//! Codex `exec --json`.
//!
//! `thread.started` carries the session id. One `turn.started` …
//! `turn.completed` is one turn; items inside it are reasoning, messages and
//! tool calls (`command_execution`, `file_change`, `mcp_tool_call`,
//! `web_search`). A web search's query is only known when it completes, so
//! it starts as `ToolInFlight`.

use cosmos_llm_tool::{TokenUsage, ToolOutcome, TurnStop};
use serde_json::{json, Value};

use super::{error_message, str_of, text_of, uint, Emitter, Parser};
use crate::framer::Frame;

#[derive(Debug, Default)]
pub(super) struct Codex {
    last_was_message: bool,
    last_message_newline: bool,
}

fn changes(item: &Value) -> Vec<(String, Value)> {
    let id = str_of(item, "id").unwrap_or_default();
    item.get("changes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .enumerate()
        .map(|(i, c)| {
            let input = json!({
                "path": str_of(c, "path").unwrap_or_default(),
                "kind": str_of(c, "kind").unwrap_or("update"),
            });
            (format!("{id}#{i}"), input)
        })
        .collect()
}

fn mcp_name(item: &Value) -> String {
    format!(
        "mcp__{}__{}",
        str_of(item, "server").unwrap_or("unknown"),
        str_of(item, "tool").unwrap_or("unknown")
    )
}

impl Codex {
    fn started(&mut self, out: &mut Emitter, item: &Value) {
        let id = str_of(item, "id").unwrap_or_default();
        match str_of(item, "type") {
            Some("command_execution") => {
                let command = str_of(item, "command").unwrap_or_default();
                out.tool_ready(id, "command_execution", json!({ "command": command }));
            }
            Some("file_change") => {
                for (cid, input) in changes(item) {
                    out.tool_ready(&cid, "file_change", input);
                }
            }
            Some("mcp_tool_call") => {
                let args = item.get("arguments").cloned().unwrap_or(json!({}));
                out.tool_ready(id, &mcp_name(item), args);
            }
            Some("web_search") => out.tool_in_flight(id, "web_search"),
            _ => return,
        }
        self.last_was_message = false;
    }

    fn completed(&mut self, out: &mut Emitter, item: Value) {
        let id = str_of(&item, "id").unwrap_or_default().to_owned();
        let kind = str_of(&item, "type").unwrap_or_default().to_owned();
        if kind != "agent_message" && kind != "error" && kind != "todo_list" {
            self.last_was_message = false;
        }
        match kind.as_str() {
            "reasoning" => out.thinking(str_of(&item, "text").unwrap_or_default()),
            "agent_message" => {
                let text = str_of(&item, "text").unwrap_or_default();
                if text.is_empty() {
                    return;
                }
                // Consecutive messages need a line break between them.
                if self.last_was_message && !self.last_message_newline && !text.starts_with('\n') {
                    out.text("\n");
                }
                out.text(text);
                self.last_was_message = true;
                self.last_message_newline = text.ends_with('\n');
            }
            "command_execution" => {
                self.started(out, &item);
                let output = text_of(item.get("aggregated_output").unwrap_or(&Value::Null));
                let result = match item.get("exit_code").and_then(Value::as_i64) {
                    Some(code) => {
                        ToolOutcome::text(output).with_display(json!({ "exit_code": code }))
                    }
                    None if str_of(&item, "status") == Some("failed") => ToolOutcome::error(output),
                    None => ToolOutcome::text(output),
                };
                out.tool_finished(&id, result);
            }
            "file_change" => {
                let failed = str_of(&item, "status") == Some("failed");
                for (cid, input) in changes(&item) {
                    out.tool_ready(&cid, "file_change", input.clone());
                    let summary = format!(
                        "{} {}",
                        input["kind"].as_str().unwrap_or_default(),
                        input["path"].as_str().unwrap_or_default()
                    );
                    out.tool_finished(
                        &cid,
                        if failed {
                            ToolOutcome::error(summary)
                        } else {
                            ToolOutcome::text(summary)
                        },
                    );
                }
            }
            "mcp_tool_call" => {
                self.started(out, &item);
                let result = match item.get("error").filter(|e| !e.is_null()) {
                    Some(e) => ToolOutcome::error(error_message(Some(e), "MCP tool failed")),
                    None => {
                        let r = item.get("result").cloned().unwrap_or(Value::Null);
                        let content = r.get("content").cloned().unwrap_or(r);
                        if str_of(&item, "status") == Some("failed") {
                            ToolOutcome::error(text_of(&content))
                        } else {
                            ToolOutcome::text(text_of(&content))
                        }
                    }
                };
                out.tool_finished(&id, result);
            }
            "web_search" => {
                out.tool_in_flight(&id, "web_search");
                let query = str_of(&item, "query")
                    .or_else(|| item.get("action").and_then(|a| str_of(a, "query")))
                    .unwrap_or_default();
                out.tool_ready(&id, "web_search", json!({ "query": query }));
                out.tool_finished(&id, ToolOutcome::text(""));
            }
            // Non-fatal notices and plan updates have no event of their own.
            _ => out.raw(json!({"type": "item.completed", "item": item})),
        }
    }
}

impl Parser for Codex {
    fn frame(&mut self, out: &mut Emitter, frame: Frame) {
        let Frame::Json(v) = frame else {
            return out.raw_frame(frame);
        };
        match str_of(&v, "type") {
            Some("thread.started") => {
                out.session_id = str_of(&v, "thread_id").map(str::to_owned);
            }
            Some("turn.started") => {
                self.last_was_message = false;
                out.begin_turn();
            }
            Some("item.started") => {
                if let Some(item) = v.get("item") {
                    self.started(out, item);
                }
            }
            Some("item.completed") => {
                if let Some(item) = v.get("item").cloned() {
                    self.completed(out, item);
                }
            }
            Some("turn.completed") => {
                let u = v.get("usage").cloned().unwrap_or(Value::Null);
                out.ensure_turn();
                out.usage(TokenUsage {
                    prompt_tokens: uint(&u, "input_tokens"),
                    completion_tokens: uint(&u, "output_tokens"),
                    cache_read_tokens: uint(&u, "cached_input_tokens"),
                    reasoning_tokens: uint(&u, "reasoning_output_tokens"),
                    steps: 1,
                    ..TokenUsage::default()
                });
                out.close_turn(TurnStop::EndTurn);
                out.ended = true;
            }
            Some("turn.failed") | Some("error") => {
                let e = v.get("error").or_else(|| v.get("message"));
                let message = error_message(e, "Codex turn failed");
                // Codex reports its own reconnect loop as error frames.
                if message.starts_with("Reconnecting") {
                    out.raw(v);
                } else if !out.errored {
                    out.error(message);
                }
            }
            _ => out.raw(v),
        }
    }
}
