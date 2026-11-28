//! The agent side of ACP: our events lowered to `session/update`s, and
//! permission questions put to an ACP client.
//!
//! The client in this module's parent reads an ACP agent; a host that *is*
//! an ACP agent (agent-core's `exec --protocol acp`) needs the reverse.
//! Everything here is pure: [`UpdateEncoder`] turns `AgentEvent`s into the
//! `update` objects of `session/update` notifications, and the permission
//! helpers build a `session/request_permission` and read its answer back
//! as a [`Decision`]. The JSON-RPC framing is [`crate::jsonrpc`].
//!
//! Round trip: the updates an encoder writes, read by this crate's ACP
//! normalizer, give back the same text, thinking and tool rows.
//!
//! ```
//! use cosmos_llm_backend::acp::server::UpdateEncoder;
//! use cosmos_llm_tool::AgentEvent;
//!
//! let mut enc = UpdateEncoder::new();
//! let updates = enc.encode(&AgentEvent::TextDelta { text: "Hi".into() });
//! assert_eq!(updates[0]["sessionUpdate"], "agent_message_chunk");
//! assert_eq!(updates[0]["content"]["text"], "Hi");
//! ```

use std::collections::HashMap;

use cosmos_llm_tool::human_input::{HumanInputRequest, InputKind, UserAnswer};
use cosmos_llm_tool::{
    AgentEvent, ApprovalRequest, ApprovalScope, Decision, StopReason, TokenUsage,
};
use serde_json::{json, Map, Value};

use super::permission::{PermissionOption, PermissionOptionKind, PermissionOutcome};

/// The ACP tool `kind` for one of our tool names.
///
/// ```
/// use cosmos_llm_backend::acp::server::tool_kind;
///
/// assert_eq!(tool_kind("bash"), "execute");
/// assert_eq!(tool_kind("edit"), "edit");
/// assert_eq!(tool_kind("my_tool"), "other");
/// ```
pub fn tool_kind(name: &str) -> &'static str {
    match name {
        "read" | "ls" | "load_skill" => "read",
        "grep" | "glob" | "search" => "search",
        "write" | "edit" | "multi_edit" | "apply_patch" => "edit",
        "bash" | "shell" => "execute",
        "web_fetch" | "web_search" | "webfetch" => "fetch",
        "todo_write" | "think" | "ask_user" => "think",
        _ => "other",
    }
}

/// The ACP `stopReason` for how our run ended. `None` (the run failed) has
/// no stop reason; the prompt gets an error response instead.
///
/// ```
/// use cosmos_llm_backend::acp::server::stop_reason;
/// use cosmos_llm_tool::StopReason;
///
/// assert_eq!(stop_reason(Some(StopReason::Interrupted)), Some("cancelled"));
/// assert_eq!(stop_reason(None), None);
/// ```
pub fn stop_reason(reason: Option<StopReason>) -> Option<&'static str> {
    Some(match reason? {
        StopReason::Finished => "end_turn",
        StopReason::Steps | StopReason::Budget | StopReason::TimedOut => "max_turn_requests",
        StopReason::Interrupted | StopReason::Aborted => "cancelled",
        StopReason::LoopDetected | StopReason::OutputRejected => "refusal",
        _ => "end_turn",
    })
}

/// ACP's (unstable) prompt-response `usage`, as this crate's client reads it.
pub fn usage_wire(u: &TokenUsage) -> Value {
    json!({
        "inputTokens": u.prompt_tokens,
        "outputTokens": u.completion_tokens,
        "totalTokens": u.total_tokens,
        "cachedReadTokens": u.cache_read_tokens,
        "cachedWriteTokens": u.cache_write_tokens,
        "thoughtTokens": u.reasoning_tokens,
    })
}

#[derive(Debug, Default)]
struct Row {
    name: String,
    announced: bool,
}

/// Lowers our events to ACP `session/update` payloads.
///
/// | Event | Update |
/// |---|---|
/// | `TextDelta` | `agent_message_chunk` |
/// | `ThinkingDelta` | `agent_thought_chunk` |
/// | `ToolCallStarted` | `tool_call` (`pending`) |
/// | `ToolCallReady` | `tool_call_update` with `rawInput` (a `tool_call` if not started) |
/// | `ToolCallTarget` | `tool_call_update` with `locations` |
/// | `ToolInFlight`, `ToolStarted` | `tool_call_update` `in_progress` |
/// | `ToolFinished` | `tool_call_update` `completed` or `failed`, with the result as text content |
/// | `InputDelivered` | `user_message_chunk` |
///
/// Everything else has no update. `Usage` is summed for the prompt's
/// response ([`UpdateEncoder::usage`]).
#[derive(Debug, Default)]
pub struct UpdateEncoder {
    rows: HashMap<String, Row>,
    usage: TokenUsage,
    saw_usage: bool,
}

impl UpdateEncoder {
    /// An encoder with no rows.
    pub fn new() -> Self {
        Self::default()
    }

    /// Starts a new prompt: usage counts from zero. Rows are kept, so a
    /// late update for an earlier call still refers to it.
    pub fn begin_prompt(&mut self) {
        self.usage = TokenUsage::default();
        self.saw_usage = false;
    }

    /// The prompt's usage so far, in ACP's shape, if any was reported.
    pub fn usage(&self) -> Option<Value> {
        self.saw_usage.then(|| usage_wire(&self.usage))
    }

    fn announce(&mut self, call_id: &str, name: &str, input: Option<&Value>) -> Value {
        let row = self.rows.entry(call_id.to_owned()).or_default();
        row.name = name.to_owned();
        row.announced = true;
        let mut u = json!({
            "sessionUpdate": "tool_call",
            "toolCallId": call_id,
            "title": name,
            "kind": tool_kind(name),
            "status": "pending",
        });
        if let Some(i) = input {
            u["rawInput"] = i.clone();
            if let Some(l) = locations(i, &[]) {
                u["locations"] = l;
            }
        }
        u
    }

    fn update(call_id: &str, fields: Value) -> Value {
        let mut u = json!({"sessionUpdate": "tool_call_update", "toolCallId": call_id});
        if let (Value::Object(m), Value::Object(f)) = (&mut u, fields) {
            m.extend(f);
        }
        u
    }

    /// The updates for one event (often none).
    pub fn encode(&mut self, event: &AgentEvent) -> Vec<Value> {
        let known =
            |rows: &HashMap<String, Row>, id: &str| rows.get(id).is_some_and(|r| r.announced);
        match event {
            AgentEvent::TextDelta { text } if !text.is_empty() => vec![json!({
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": text},
            })],
            AgentEvent::ThinkingDelta { text } if !text.is_empty() => vec![json!({
                "sessionUpdate": "agent_thought_chunk",
                "content": {"type": "text", "text": text},
            })],
            AgentEvent::InputDelivered { text } => vec![json!({
                "sessionUpdate": "user_message_chunk",
                "content": {"type": "text", "text": text},
            })],
            AgentEvent::ToolCallStarted { call_id, name, .. } => {
                if known(&self.rows, call_id) {
                    return Vec::new();
                }
                vec![self.announce(call_id, name, None)]
            }
            AgentEvent::ToolCallReady {
                call_id,
                name,
                input,
                ..
            } => {
                if !known(&self.rows, call_id) {
                    return vec![self.announce(call_id, name, Some(input))];
                }
                let mut f = json!({"rawInput": input});
                if let Some(l) = locations(input, &[]) {
                    f["locations"] = l;
                }
                vec![Self::update(call_id, f)]
            }
            AgentEvent::ToolCallTarget { call_id, path } if known(&self.rows, call_id) => {
                vec![Self::update(
                    call_id,
                    json!({"locations": [{"path": path}]}),
                )]
            }
            AgentEvent::ToolInFlight { call_id, name, .. } => {
                let mut out = Vec::new();
                if !known(&self.rows, call_id) {
                    out.push(self.announce(call_id, name, None));
                }
                out.push(Self::update(call_id, json!({"status": "in_progress"})));
                out
            }
            AgentEvent::ToolStarted { call_id } if known(&self.rows, call_id) => {
                vec![Self::update(call_id, json!({"status": "in_progress"}))]
            }
            AgentEvent::ToolFinished { call_id, result } => {
                let mut out = Vec::new();
                if !known(&self.rows, call_id) {
                    out.push(self.announce(call_id, "tool", None));
                }
                let status = if result.is_error {
                    "failed"
                } else {
                    "completed"
                };
                out.push(Self::update(
                    call_id,
                    json!({
                        "status": status,
                        "content": [{"type": "content", "content": {"type": "text", "text": result.as_text()}}],
                    }),
                ));
                out
            }
            AgentEvent::Usage { turn, .. } => {
                self.usage.add(turn);
                self.saw_usage = true;
                Vec::new()
            }
            _ => Vec::new(),
        }
    }
}

/// `[{"path"}]` for a call's file arguments and hinted paths, if any.
fn locations(input: &Value, extra: &[String]) -> Option<Value> {
    let mut paths: Vec<String> = ["file_path", "path"]
        .iter()
        .filter_map(|k| input.get(*k).and_then(Value::as_str).map(str::to_owned))
        .collect();
    paths.extend(extra.iter().cloned());
    paths.dedup();
    (!paths.is_empty())
        .then(|| Value::Array(paths.into_iter().map(|p| json!({"path": p})).collect()))
}

/// The options offered for a tool-call approval.
pub fn approval_options() -> Vec<PermissionOption> {
    vec![
        PermissionOption::new("allow_once", "Allow", PermissionOptionKind::AllowOnce),
        PermissionOption::new(
            "allow_always",
            "Always allow this tool",
            PermissionOptionKind::AllowAlways,
        ),
        PermissionOption::new("reject_once", "Reject", PermissionOptionKind::RejectOnce),
    ]
}

/// The `session/request_permission` params for one of our approvals.
pub fn approval_params(session_id: &str, req: &ApprovalRequest) -> Value {
    let mut tool_call = json!({
        "toolCallId": req.call_id,
        "title": req.tool,
        "kind": tool_kind(&req.tool),
        "status": "pending",
        "rawInput": req.input,
    });
    let hinted: Vec<String> = req
        .hints
        .paths
        .iter()
        .map(|p| p.to_string_lossy().into_owned())
        .collect();
    if let Some(l) = locations(&req.input, &hinted) {
        tool_call["locations"] = l;
    }
    if let Some(p) = &req.preview {
        tool_call["content"] =
            json!([{"type": "content", "content": {"type": "text", "text": preview_text(p)}}]);
    }
    json!({
        "sessionId": session_id,
        "toolCall": tool_call,
        "options": approval_options().iter().map(PermissionOption::to_wire).collect::<Vec<_>>(),
    })
}

fn preview_text(p: &Value) -> String {
    match p {
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

/// Our decision for the client's answer to [`approval_params`].
/// `allow_always` covers every later call to the same tool.
///
/// ```
/// use cosmos_llm_backend::acp::server::approval_decision;
/// use cosmos_llm_backend::acp::PermissionOutcome;
/// use cosmos_llm_tool::Decision;
///
/// let picked = PermissionOutcome::from_wire(&serde_json::json!(
///     {"outcome": {"outcome": "selected", "optionId": "reject_once"}}
/// ));
/// assert!(matches!(approval_decision(&picked, "bash"), Decision::Deny { .. }));
/// assert_eq!(approval_decision(&PermissionOutcome::Cancelled, "bash"), Decision::Abort);
/// ```
pub fn approval_decision(outcome: &PermissionOutcome, tool: &str) -> Decision {
    match outcome {
        PermissionOutcome::Selected { option_id } => match option_id.as_str() {
            "allow_once" => Decision::Allow,
            "allow_always" => Decision::AllowAlways {
                scope: ApprovalScope::Tool {
                    name: tool.to_owned(),
                },
            },
            _ => Decision::deny("The user rejected this tool call."),
        },
        _ => Decision::Abort,
    }
}

/// How an `ask_user` question is put to an ACP client: a permission
/// request whose options are the answers. Only choices and confirmations
/// fit; a form has no ACP shape and is `None` (answer it
/// [`UserAnswer::Unavailable`], so its default applies).
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct InputQuestion {
    /// The `session/request_permission` params.
    pub params: Value,
    /// The answer value for each option id.
    pub answers: Vec<(String, Value)>,
}

/// The option id that declines a question.
pub const DECLINE_OPTION_ID: &str = "decline";

/// The permission request for a question, when it fits one.
///
/// ```
/// use cosmos_llm_backend::acp::server::input_question;
/// use cosmos_llm_tool::human_input::HumanInputRequest;
///
/// let q = input_question("s1", &HumanInputRequest::choice("q1", "Which?", ["a", "b"])).unwrap();
/// assert_eq!(q.answers.len(), 2);
/// assert_eq!(q.params["options"].as_array().unwrap().len(), 3);
/// ```
pub fn input_question(session_id: &str, req: &HumanInputRequest) -> Option<InputQuestion> {
    let answers: Vec<(String, String, Value)> = match req.kind {
        InputKind::Confirmation => vec![
            ("yes".into(), "Yes".into(), Value::Bool(true)),
            ("no".into(), "No".into(), Value::Bool(false)),
        ],
        InputKind::Choice => req
            .schema
            .get("enum")
            .and_then(Value::as_array)?
            .iter()
            .enumerate()
            .map(|(i, v)| {
                let label = v.as_str().map_or_else(|| v.to_string(), str::to_owned);
                (format!("option_{i}"), label, v.clone())
            })
            .collect(),
        _ => return None,
    };
    let mut options: Vec<Value> = answers
        .iter()
        .map(|(id, name, value)| {
            let kind = if *value == Value::Bool(false) {
                PermissionOptionKind::RejectOnce
            } else {
                PermissionOptionKind::AllowOnce
            };
            PermissionOption::new(id.clone(), name.clone(), kind).to_wire()
        })
        .collect();
    if req.kind != InputKind::Confirmation {
        options.push(
            PermissionOption::new(
                DECLINE_OPTION_ID,
                "Decline",
                PermissionOptionKind::RejectOnce,
            )
            .to_wire(),
        );
    }
    let mut raw = Map::new();
    raw.insert("prompt".into(), Value::String(req.prompt.clone()));
    if let Some(d) = &req.detail {
        raw.insert("detail".into(), d.clone());
    }
    let params = json!({
        "sessionId": session_id,
        "toolCall": {
            "toolCallId": req.id,
            "title": req.prompt,
            "kind": "think",
            "status": "pending",
            "rawInput": Value::Object(raw),
        },
        "options": options,
    });
    Some(InputQuestion {
        params,
        answers: answers.into_iter().map(|(id, _, v)| (id, v)).collect(),
    })
}

impl InputQuestion {
    /// The answer for the client's response.
    pub fn answer(&self, outcome: &PermissionOutcome) -> UserAnswer {
        match outcome {
            PermissionOutcome::Selected { option_id } => self
                .answers
                .iter()
                .find(|(id, _)| id == option_id)
                .map_or_else(
                    || UserAnswer::Declined {
                        reason: Some("The user declined to answer.".into()),
                    },
                    |(_, v)| UserAnswer::answered(v.clone()),
                ),
            _ => UserAnswer::Declined {
                reason: Some("The question was cancelled.".into()),
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::framer::Frame;
    use crate::normalize::{for_format, NormalizeOptions};
    use crate::spec::StreamFormat;
    use cosmos_llm_tool::{ToolOrigin, ToolOutcome};

    #[test]
    fn our_events_survive_a_round_trip_through_the_acp_normalizer() {
        let events = vec![
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::ThinkingDelta {
                text: "plan".into(),
            },
            AgentEvent::ToolCallStarted {
                call_id: "c1".into(),
                name: "bash".into(),
                origin: ToolOrigin::Native,
            },
            AgentEvent::ToolCallReady {
                call_id: "c1".into(),
                name: "bash".into(),
                input: json!({"command": "ls"}),
                origin: ToolOrigin::Native,
            },
            AgentEvent::ToolStarted {
                call_id: "c1".into(),
            },
            AgentEvent::ToolFinished {
                call_id: "c1".into(),
                result: ToolOutcome::text("a.rs"),
            },
            AgentEvent::TextDelta {
                text: "Done".into(),
            },
        ];
        let mut enc = UpdateEncoder::new();
        let mut n = for_format(StreamFormat::AcpJsonRpc, NormalizeOptions::new("us")).unwrap();
        let mut back = Vec::new();
        for e in &events {
            for u in enc.encode(e) {
                let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s", "update": u}});
                back.extend(n.feed(Frame::Json(msg)));
            }
        }
        let text: String = back
            .iter()
            .filter_map(|e| match e {
                AgentEvent::TextDelta { text } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(text, "Done");
        assert!(back.contains(&AgentEvent::ThinkingDelta {
            text: "plan".into()
        }));
        assert!(back.iter().any(|e| matches!(e, AgentEvent::ToolCallReady { name, input, .. } if name == "bash" && input == &json!({"command": "ls"}))));
        assert!(back.contains(&AgentEvent::ToolStarted {
            call_id: "c1".into()
        }));
        assert!(back.iter().any(|e| matches!(e, AgentEvent::ToolFinished { result, .. } if result.as_text() == "a.rs" && !result.is_error)));
    }

    #[test]
    fn an_approval_offers_three_options_and_reads_back() {
        let req = ApprovalRequest::new("c1", "write", json!({"file_path": "a.txt"}));
        let p = approval_params("s1", &req);
        assert_eq!(p["toolCall"]["kind"], "edit");
        assert_eq!(p["toolCall"]["locations"], json!([{"path": "a.txt"}]));
        let options: Vec<PermissionOption> = p["options"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(PermissionOption::from_wire)
            .collect();
        assert_eq!(options, approval_options());
        let always = PermissionOutcome::Selected {
            option_id: "allow_always".into(),
        };
        assert_eq!(
            approval_decision(&always, "write"),
            Decision::AllowAlways {
                scope: ApprovalScope::Tool {
                    name: "write".into()
                }
            }
        );
    }

    #[test]
    fn a_confirmation_maps_yes_and_no() {
        let q = input_question("s", &HumanInputRequest::confirmation("q", "Ship?")).unwrap();
        let no = PermissionOutcome::Selected {
            option_id: "no".into(),
        };
        assert_eq!(q.answer(&no), UserAnswer::answered(json!(false)));
        assert!(input_question(
            "s",
            &HumanInputRequest::form("f", "Who?", json!({"type": "object"}))
        )
        .is_none());
    }
}
