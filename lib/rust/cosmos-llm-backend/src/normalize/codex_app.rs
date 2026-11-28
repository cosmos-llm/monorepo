//! `codex app-server` notifications to our events.
//!
//! [`CodexAppStream`] is driven by the live driver in [`crate::codex_app`],
//! which adds the approval events, and as a [`Normalizer`] over a recorded
//! server's stdout, one JSON-RPC message per frame.
//!
//! One Codex turn (`turn/started` … `turn/completed`) is one turn. Items
//! map as in `codex exec --json` ([`super::codex`]), with camelCase types:
//! `commandExecution` (with `item/commandExecution/outputDelta` as
//! `ToolOutputDelta`), `fileChange` (one row per changed file, `<item>#<n>`,
//! announced early by `item/fileChange/patchUpdated` on servers that send
//! it), `mcpToolCall`, `webSearch`. Text and reasoning stream from
//! `item/agentMessage/delta` and `item/reasoning/*Delta`; an item that
//! never streamed is sent whole when it completes. Usage is the change in
//! `thread/tokenUsage/updated`'s thread total over the turn.

use std::collections::{HashMap, HashSet};

use cosmos_llm_tool::{
    AgentEvent, ApprovalRequest, Decision, TokenUsage, ToolHints, ToolOutcome, TurnStop,
};
use serde_json::{json, Value};

use super::{error_message, str_of, text_of, uint, Emitter, NormalizeOptions, Normalizer};
use crate::framer::Frame;
use crate::jsonrpc::{parse, Incoming};

/// The tool names Codex's items run under, before the [`ToolNameMap`].
///
/// [`ToolNameMap`]: crate::ToolNameMap
const COMMAND: &str = "command_execution";
const FILE_CHANGE: &str = "file_change";
const WEB_SEARCH: &str = "web_search";

/// The server's notifications, tool rows and turn ends.
pub(crate) struct CodexAppStream {
    out: Emitter,
    /// Item ids that streamed deltas, so their completion sends no text.
    streamed: HashSet<String>,
    /// The last agent message item and whether it ended with a newline.
    last_message: Option<(String, bool)>,
    /// Calls shown, in order, to close at the end.
    order: Vec<String>,
    /// Our denial text per call, used when the server closes it.
    denied: HashMap<String, String>,
    /// The latest thread total, and the total when the turn began.
    total: TokenUsage,
    base: TokenUsage,
    turn_id: Option<String>,
}

fn changes(item: &Value) -> Vec<(String, Value)> {
    let id = str_of(item, "id").unwrap_or_default();
    item.get("changes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .enumerate()
        .map(|(i, c)| (format!("{id}#{i}"), change_input(c)))
        .collect()
}

fn change_input(c: &Value) -> Value {
    // `kind` is `{"type": "add"}` here, a plain string in `exec --json`.
    let kind = match c.get("kind") {
        Some(Value::String(s)) => s.clone(),
        Some(k) => str_of(k, "type").unwrap_or("update").to_owned(),
        None => "update".to_owned(),
    };
    json!({"path": str_of(c, "path").unwrap_or_default(), "kind": kind})
}

fn mcp_name(item: &Value) -> String {
    format!(
        "mcp__{}__{}",
        str_of(item, "server").unwrap_or("unknown"),
        str_of(item, "tool").unwrap_or("unknown")
    )
}

/// `thread/tokenUsage/updated`'s `{totalTokens, inputTokens, ...}`.
pub(crate) fn usage_of(u: &Value) -> TokenUsage {
    TokenUsage {
        prompt_tokens: uint(u, "inputTokens"),
        completion_tokens: uint(u, "outputTokens"),
        total_tokens: uint(u, "totalTokens"),
        cache_read_tokens: uint(u, "cachedInputTokens"),
        cache_write_tokens: uint(u, "cacheWriteInputTokens"),
        reasoning_tokens: uint(u, "reasoningOutputTokens"),
        ..TokenUsage::default()
    }
}

fn minus(a: &TokenUsage, b: &TokenUsage) -> TokenUsage {
    TokenUsage {
        prompt_tokens: a.prompt_tokens.saturating_sub(b.prompt_tokens),
        completion_tokens: a.completion_tokens.saturating_sub(b.completion_tokens),
        total_tokens: a.total_tokens.saturating_sub(b.total_tokens),
        cache_read_tokens: a.cache_read_tokens.saturating_sub(b.cache_read_tokens),
        cache_write_tokens: a.cache_write_tokens.saturating_sub(b.cache_write_tokens),
        reasoning_tokens: a.reasoning_tokens.saturating_sub(b.reasoning_tokens),
        steps: 1,
        ..TokenUsage::default()
    }
}

impl CodexAppStream {
    pub(crate) fn new(options: NormalizeOptions) -> Self {
        Self::from_emitter(Emitter::new(options))
    }

    pub(super) fn from_emitter(out: Emitter) -> Self {
        Self {
            out,
            streamed: HashSet::new(),
            last_message: None,
            order: Vec::new(),
            denied: HashMap::new(),
            total: TokenUsage::default(),
            base: TokenUsage::default(),
            turn_id: None,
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

    pub(crate) fn turn_id(&self) -> Option<&str> {
        self.turn_id.as_deref()
    }

    pub(crate) fn set_turn_id(&mut self, id: &str) {
        self.turn_id = Some(id.to_owned());
    }

    pub(crate) fn raw(&mut self, value: Value) {
        self.out.raw(value);
    }

    fn shown(&mut self, id: &str) {
        if !self.order.iter().any(|o| o == id) {
            self.order.push(id.to_owned());
        }
    }

    /// The call's arguments are known and the server runs it: `ToolStarted`
    /// now if it was announced (or approved) earlier.
    fn begin(&mut self, id: &str, raw: &str, input: Value) {
        self.shown(id);
        if self.out.call_state(id).is_some_and(|(ready, _)| ready) {
            self.out.tool_running(id, raw);
        } else {
            self.out.tool_ready(id, raw, input);
        }
    }

    /// Known, but waiting (a patch preview, an approval).
    fn announce(&mut self, id: &str, raw: &str, input: Value) {
        self.shown(id);
        self.out.tool_ready_waiting(id, raw, input);
    }

    fn finish(&mut self, id: &str, result: ToolOutcome) {
        self.out.tool_finished(id, result);
    }

    /// The text for a call the server closed after we declined it.
    fn declined(&self, id: &str, fallback: String) -> ToolOutcome {
        let text = self.denied.get(id).cloned().unwrap_or_else(|| {
            if fallback.is_empty() {
                "declined".to_owned()
            } else {
                fallback
            }
        });
        ToolOutcome::error(text).with_display(json!({"status": "declined"}))
    }

    fn message_text(&mut self, id: &str, text: &str) {
        if text.is_empty() {
            return;
        }
        let new_item = self.last_message.as_ref().map(|(i, _)| i.as_str()) != Some(id);
        if new_item {
            if let Some((_, false)) = &self.last_message {
                if !text.starts_with('\n') {
                    self.out.text("\n");
                }
            }
        }
        self.out.text(text);
        self.last_message = Some((id.to_owned(), text.ends_with('\n')));
    }

    /// One notification.
    pub(crate) fn notification(&mut self, method: &str, params: &Value) {
        let item_id = || str_of(params, "itemId").unwrap_or_default().to_owned();
        match method {
            "thread/started" => {
                if let Some(id) = params.get("thread").and_then(|t| str_of(t, "id")) {
                    let id = id.to_owned();
                    self.set_session_id(&id);
                }
            }
            "turn/started" => {
                if let Some(id) = params.get("turn").and_then(|t| str_of(t, "id")) {
                    let id = id.to_owned();
                    self.set_turn_id(&id);
                }
                self.begin_turn();
            }
            "item/started" => {
                if let Some(item) = params.get("item") {
                    self.item_started(item);
                }
            }
            "item/completed" => {
                if let Some(item) = params.get("item").cloned() {
                    self.item_completed(&item);
                }
            }
            "item/agentMessage/delta" => {
                let id = item_id();
                self.streamed.insert(id.clone());
                self.message_text(&id, str_of(params, "delta").unwrap_or_default());
            }
            "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta" => {
                self.streamed.insert(item_id());
                self.out
                    .thinking(str_of(params, "delta").unwrap_or_default());
            }
            "item/commandExecution/outputDelta" => {
                self.out
                    .tool_output(&item_id(), str_of(params, "delta").unwrap_or_default());
            }
            "item/fileChange/patchUpdated" => {
                let item = json!({"id": item_id(), "changes": params.get("changes").cloned().unwrap_or(Value::Null)});
                for (cid, input) in changes(&item) {
                    self.announce(&cid, FILE_CHANGE, input);
                }
            }
            "thread/tokenUsage/updated" => {
                if let Some(total) = params.get("tokenUsage").and_then(|u| u.get("total")) {
                    self.total = usage_of(total);
                }
            }
            "turn/completed" => {
                let turn = params.get("turn").cloned().unwrap_or(Value::Null);
                self.turn_completed(&turn);
            }
            "error" => {
                if params.get("willRetry").and_then(Value::as_bool) == Some(true) {
                    self.out.raw(json!({"method": method, "params": params}));
                } else if !self.out.errored {
                    let message = error_message(params.get("error"), "Codex turn failed");
                    let retry = crate::driver::transient(&message);
                    self.out.error_with(message, retry);
                }
            }
            _ => self.out.raw(json!({"method": method, "params": params})),
        }
    }

    pub(crate) fn begin_turn(&mut self) {
        self.base = self.total;
        self.last_message = None;
        self.out.begin_turn();
    }

    fn item_started(&mut self, item: &Value) {
        let id = str_of(item, "id").unwrap_or_default().to_owned();
        match str_of(item, "type") {
            Some("commandExecution") => {
                let command = text_of(item.get("command").unwrap_or(&Value::Null));
                self.begin(&id, COMMAND, json!({ "command": command }));
            }
            Some("fileChange") => {
                for (cid, input) in changes(item) {
                    self.begin(&cid, FILE_CHANGE, input);
                }
                // An approval was asked for the whole item.
                if self.out.call_state(&id).is_some() {
                    self.out.tool_running(&id, FILE_CHANGE);
                }
            }
            Some("mcpToolCall") => {
                let args = item.get("arguments").cloned().unwrap_or(json!({}));
                self.begin(&id, &mcp_name(item), args);
            }
            Some("webSearch") => {
                self.shown(&id);
                self.out.tool_in_flight(&id, WEB_SEARCH);
            }
            _ => {}
        }
    }

    fn item_completed(&mut self, item: &Value) {
        let id = str_of(item, "id").unwrap_or_default().to_owned();
        let status = str_of(item, "status").unwrap_or("completed");
        match str_of(item, "type").unwrap_or_default() {
            "agentMessage" => {
                if !self.streamed.contains(&id) {
                    let text = str_of(item, "text").unwrap_or_default().to_owned();
                    self.message_text(&id, &text);
                }
            }
            "reasoning" => {
                if !self.streamed.contains(&id) {
                    let parts = |k: &str| -> Vec<String> {
                        item.get(k)
                            .and_then(Value::as_array)
                            .map(|a| {
                                a.iter()
                                    .filter_map(Value::as_str)
                                    .map(str::to_owned)
                                    .collect()
                            })
                            .unwrap_or_default()
                    };
                    let mut text = parts("summary");
                    if text.is_empty() {
                        text = parts("content");
                    }
                    self.out.thinking(&text.join("\n\n"));
                }
            }
            "commandExecution" => {
                let command = text_of(item.get("command").unwrap_or(&Value::Null));
                if status == "declined" {
                    self.announce(&id, COMMAND, json!({ "command": command }));
                    let r = self.declined(&id, String::new());
                    return self.finish(&id, r);
                }
                self.begin(&id, COMMAND, json!({ "command": command }));
                let output = text_of(item.get("aggregatedOutput").unwrap_or(&Value::Null));
                let code = item.get("exitCode").and_then(Value::as_i64);
                let result = if status == "failed" {
                    ToolOutcome::error(output)
                } else {
                    ToolOutcome::text(output)
                };
                let result = match code {
                    Some(c) => result.with_display(json!({ "exit_code": c })),
                    None => result,
                };
                self.finish(&id, result);
            }
            "fileChange" => {
                let mut summaries = Vec::new();
                for (cid, input) in changes(item) {
                    let summary = format!(
                        "{} {}",
                        input["kind"].as_str().unwrap_or_default(),
                        input["path"].as_str().unwrap_or_default()
                    );
                    let result = match status {
                        "declined" => {
                            self.announce(&cid, FILE_CHANGE, input);
                            self.declined(&id, summary.clone())
                        }
                        "failed" => {
                            self.begin(&cid, FILE_CHANGE, input);
                            ToolOutcome::error(summary.clone())
                        }
                        _ => {
                            self.begin(&cid, FILE_CHANGE, input);
                            ToolOutcome::text(summary.clone())
                        }
                    };
                    self.finish(&cid, result);
                    summaries.push(summary);
                }
                // The row the approval was asked on.
                if self.out.call_state(&id).is_some() {
                    let text = summaries.join("\n");
                    let result = match status {
                        "declined" => self.declined(&id, text),
                        "failed" => ToolOutcome::error(text),
                        _ => ToolOutcome::text(text),
                    };
                    self.finish(&id, result);
                }
            }
            "mcpToolCall" => {
                let args = item.get("arguments").cloned().unwrap_or(json!({}));
                self.begin(&id, &mcp_name(item), args);
                let result = match item.get("error").filter(|e| !e.is_null()) {
                    Some(e) => ToolOutcome::error(error_message(Some(e), "MCP tool failed")),
                    None => {
                        let r = item.get("result").cloned().unwrap_or(Value::Null);
                        let content = r.get("content").cloned().unwrap_or(r);
                        if status == "failed" {
                            ToolOutcome::error(text_of(&content))
                        } else {
                            ToolOutcome::text(text_of(&content))
                        }
                    }
                };
                self.finish(&id, result);
            }
            "webSearch" => {
                self.shown(&id);
                self.out.tool_in_flight(&id, WEB_SEARCH);
                let query = str_of(item, "query")
                    .or_else(|| item.get("action").and_then(|a| str_of(a, "query")))
                    .unwrap_or_default();
                self.out
                    .tool_ready(&id, WEB_SEARCH, json!({ "query": query }));
                self.finish(&id, ToolOutcome::text(""));
            }
            "userMessage" => {}
            _ => self
                .out
                .raw(json!({"method": "item/completed", "params": {"item": item}})),
        }
    }

    fn turn_completed(&mut self, turn: &Value) {
        let status = str_of(turn, "status").unwrap_or("completed");
        let interrupted = status == "interrupted";
        self.close_rows(interrupted);
        if status == "failed" && !self.out.errored {
            let message = error_message(turn.get("error"), "Codex turn failed");
            let retry = crate::driver::transient(&message);
            self.out.error_with(message, retry);
        }
        self.out.ensure_turn();
        let used = minus(&self.total, &self.base);
        if used.total_tokens > 0 || used.prompt_tokens > 0 || used.completion_tokens > 0 {
            self.out.usage(used);
        }
        self.base = self.total;
        let stop = if interrupted {
            TurnStop::Interrupted
        } else {
            TurnStop::EndTurn
        };
        self.out.close_turn(stop);
        self.out.ended = true;
    }

    /// An approval request's call: its row (waiting), and the request for
    /// our approver. `kind` is the request's method.
    pub(crate) fn approval(&mut self, method: &str, params: &Value) -> ApprovalRequest {
        let id = str_of(params, "itemId")
            .or_else(|| str_of(params, "approvalId"))
            .unwrap_or("codex-approval")
            .to_owned();
        let reason = str_of(params, "reason").map(str::to_owned);
        let (raw, input, hints) = if method.contains("fileChange") {
            let mut input = json!({});
            if let Some(root) = str_of(params, "grantRoot") {
                input["grant_root"] = Value::String(root.to_owned());
            }
            (FILE_CHANGE, input, ToolHints::new().destructive(true))
        } else {
            let command = text_of(params.get("command").unwrap_or(&Value::Null));
            let mut input = json!({ "command": command });
            if let Some(cwd) = str_of(params, "cwd") {
                input["cwd"] = Value::String(cwd.to_owned());
            }
            (COMMAND, input, ToolHints::new().destructive(true))
        };
        if self.out.call_state(&id).is_none() {
            self.announce(&id, raw, input.clone());
        }
        let mut req =
            ApprovalRequest::new(id, self.out.name(raw), input).with_origin(self.out.origin(raw));
        req.hints = hints;
        req.preview = reason.map(|r| json!({ "reason": r }));
        req
    }

    pub(crate) fn approval_requested(&mut self, request: ApprovalRequest) {
        self.out.push(AgentEvent::ApprovalRequested { request });
    }

    pub(crate) fn approval_resolved(&mut self, call_id: &str, decision: &Decision) {
        if let Decision::Deny { reason } = decision {
            let text = crate::driver::denial_text(reason.as_ref());
            self.denied.insert(call_id.to_owned(), text);
        }
        self.out.push(AgentEvent::ApprovalResolved {
            call_id: call_id.into(),
            decision: decision.clone(),
        });
    }

    /// The run was interrupted before the server ended the turn.
    pub(crate) fn interrupt(&mut self) {
        self.close_rows(true);
        self.out.interrupt();
    }

    /// The run failed: closes rows and sends an `Error`.
    pub(crate) fn fail(&mut self, message: impl Into<String>, retryable: bool) {
        self.close_rows(false);
        if !self.out.errored {
            self.out.error_with(message, retryable);
        }
    }

    /// Closes every call that was shown and has no result.
    fn close_rows(&mut self, interrupted: bool) {
        for id in self.order.clone() {
            let Some((_, finished)) = self.out.call_state(&id) else {
                continue;
            };
            if finished {
                continue;
            }
            let (text, reason) = match (self.denied.get(&id), interrupted) {
                (Some(d), _) => (d.clone(), "denied"),
                (None, true) => (ToolOutcome::interrupted().as_text(), "interrupted"),
                (None, false) => (
                    format!("{} never reported a result for this call", self.backend()),
                    "unreported",
                ),
            };
            let result = ToolOutcome::error(text)
                .with_display(json!({"host_synthesized": true, "reason": reason}));
            self.out.tool_finished(&id, result);
        }
    }
}

impl Normalizer for CodexAppStream {
    fn feed(&mut self, frame: Frame) -> Vec<AgentEvent> {
        match frame {
            Frame::Json(v) => match parse(v.clone()) {
                Incoming::Notification { method, params } => self.notification(&method, &params),
                Incoming::Response { result: Ok(r), .. } => {
                    if let Some(id) = r.get("thread").and_then(|t| str_of(t, "id")) {
                        let id = id.to_owned();
                        self.set_session_id(&id);
                    }
                    self.out.raw(v);
                }
                _ => self.out.raw(v),
            },
            text @ Frame::Text(_) => self.out.raw_frame(text),
        }
        self.out.take()
    }

    fn finish(&mut self) -> Vec<AgentEvent> {
        self.close_rows(false);
        self.out.close_turn(TurnStop::EndTurn);
        self.out.take()
    }

    fn interrupt(&mut self) -> Vec<AgentEvent> {
        CodexAppStream::interrupt(self);
        self.out.take()
    }

    fn session_id(&self) -> Option<&str> {
        CodexAppStream::session_id(self)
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

    fn note(method: &str, params: Value) -> Frame {
        Frame::Json(json!({"method": method, "params": params}))
    }

    fn feed_all(frames: Vec<Frame>) -> Vec<AgentEvent> {
        let mut s = CodexAppStream::new(NormalizeOptions::new("codex-app-server"));
        let mut out = Vec::new();
        for f in frames {
            out.extend(s.feed(f));
        }
        out.extend(Normalizer::finish(&mut s));
        out
    }

    #[test]
    fn a_turn_with_a_command_streams_in_loop_order() {
        let cmd = json!({"type": "commandExecution", "id": "c1", "command": "ls", "status": "inProgress"});
        let events = feed_all(vec![
            note("thread/started", json!({"thread": {"id": "thr"}})),
            note(
                "turn/started",
                json!({"threadId": "thr", "turn": {"id": "t1"}}),
            ),
            note(
                "item/reasoning/summaryTextDelta",
                json!({"itemId": "r1", "delta": "hmm"}),
            ),
            note(
                "item/completed",
                json!({"item": {"type": "reasoning", "id": "r1", "summary": ["hmm"]}}),
            ),
            note("item/started", json!({"item": cmd})),
            note(
                "item/commandExecution/outputDelta",
                json!({"itemId": "c1", "delta": "a\n"}),
            ),
            note(
                "item/completed",
                json!({"item": {"type": "commandExecution", "id": "c1", "command": "ls", "status": "completed", "aggregatedOutput": "a\n", "exitCode": 0}}),
            ),
            note(
                "item/agentMessage/delta",
                json!({"itemId": "m1", "delta": "Done"}),
            ),
            note(
                "item/completed",
                json!({"item": {"type": "agentMessage", "id": "m1", "text": "Done"}}),
            ),
            note(
                "item/completed",
                json!({"item": {"type": "agentMessage", "id": "m2", "text": "Bye"}}),
            ),
            note(
                "thread/tokenUsage/updated",
                json!({"tokenUsage": {"total": {"totalTokens": 30, "inputTokens": 20, "outputTokens": 10, "cachedInputTokens": 5}}}),
            ),
            note(
                "turn/completed",
                json!({"turn": {"id": "t1", "status": "completed"}}),
            ),
        ]);
        let kinds: Vec<String> = events
            .iter()
            .map(|e| {
                let v = serde_json::to_value(e).unwrap();
                v["type"].as_str().unwrap_or_default().to_owned()
            })
            .collect();
        assert_eq!(
            kinds,
            [
                "turn_started",
                "thinking_delta",
                "tool_call_started",
                "tool_call_ready",
                "tool_started",
                "tool_output_delta",
                "tool_finished",
                "text_delta",
                "text_delta",
                "text_delta",
                "usage",
                "turn_finished"
            ],
            "{events:?}"
        );
        let text: String = events
            .iter()
            .filter_map(|e| match e {
                AgentEvent::TextDelta { text } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(text, "Done\nBye");
        assert!(events.iter().any(|e| matches!(e, AgentEvent::Usage { turn, .. } if turn.total_tokens == 30 && turn.cache_read_tokens == 5)));
    }

    #[test]
    fn a_patch_preview_announces_rows_before_they_run() {
        let changes = json!([{"path": "a.rs", "kind": {"type": "add"}, "diff": "+x"}]);
        let events = feed_all(vec![
            note("turn/started", json!({"turn": {"id": "t1"}})),
            note(
                "item/fileChange/patchUpdated",
                json!({"itemId": "f1", "changes": changes}),
            ),
            note(
                "item/started",
                json!({"item": {"type": "fileChange", "id": "f1", "changes": changes, "status": "inProgress"}}),
            ),
            note(
                "item/completed",
                json!({"item": {"type": "fileChange", "id": "f1", "changes": changes, "status": "completed"}}),
            ),
            note(
                "turn/completed",
                json!({"turn": {"id": "t1", "status": "completed"}}),
            ),
        ]);
        let ready = events
            .iter()
            .position(
                |e| matches!(e, AgentEvent::ToolCallReady { input, .. } if input["kind"] == "add"),
            )
            .unwrap();
        let started = events
            .iter()
            .position(|e| matches!(e, AgentEvent::ToolStarted { call_id } if call_id == "f1#0"))
            .unwrap();
        assert!(ready < started);
        assert!(events.iter().any(|e| matches!(e, AgentEvent::ToolFinished { call_id, result } if call_id == "f1#0" && result.as_text() == "add a.rs")));
    }

    #[test]
    fn a_failed_turn_is_an_error_and_a_retried_error_is_not() {
        let events = feed_all(vec![
            note("turn/started", json!({"turn": {"id": "t1"}})),
            note(
                "error",
                json!({"error": {"message": "stream disconnected"}, "willRetry": true}),
            ),
            note(
                "turn/completed",
                json!({"turn": {"id": "t1", "status": "failed", "error": {"message": "model overloaded"}}}),
            ),
        ]);
        let errors: Vec<&AgentEvent> = events
            .iter()
            .filter(|e| matches!(e, AgentEvent::Error { .. }))
            .collect();
        assert_eq!(errors.len(), 1);
        assert!(
            matches!(errors[0], AgentEvent::Error { message, .. } if message == "model overloaded")
        );
    }
}
