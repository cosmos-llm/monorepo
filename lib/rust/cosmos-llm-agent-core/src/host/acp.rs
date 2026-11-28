//! The core as an ACP agent (`exec --protocol acp`).
//!
//! An editor starts the agent and speaks JSON-RPC on its stdin and stdout.
//! [`serve_acp`] answers:
//!
//! | Editor sends | We do |
//! |---|---|
//! | `initialize` | declare `loadSession`, image and embedded-context prompts, and the approval modes |
//! | `session/new` | start a core in `cwd` ([`CoreFactory`]) and return its session id |
//! | `session/load` | start a core resuming that id, replay its transcript as `user_message_chunk` / `agent_message_chunk`, return `null`; an unknown id is an error, so the editor falls back to `session/new` |
//! | `session/prompt` | `Op::UserInput` (text, images, resource links and embedded resources as text); the response waits for `RunFinished` and carries its `stopReason` and `usage` |
//! | `session/cancel` | `Op::Interrupt`; the prompt then ends `cancelled` |
//! | `session/set_mode` | `Op::SetMode` (`read_only`, `ask`, `auto_edit`, `full_auto`) |
//! | `session/set_model`, `session/set_config_option` (`model`) | `Op::SetModel` |
//!
//! Our events go out as `session/update` notifications
//! ([`UpdateEncoder`]): text and thinking chunks, and one tool row per call
//! from `pending` to `completed` or `failed`. A mode change is a
//! `current_mode_update`.
//!
//! ## Questions
//!
//! Approvals are the editor's to give. An `Event::ApprovalRequested`
//! becomes a `session/request_permission` with `allow_once`,
//! `allow_always` and `reject_once`; the answer comes back as
//! `Op::Approve` (`allow_always` grants the tool for the session, a
//! cancelled request aborts the turn). An `ask_user` choice or
//! confirmation (`AgentEvent::InputRequested`, from the core or a subagent)
//! is a permission request too, one option per answer plus `decline`, and
//! goes back as `Op::RespondInput`. A form question has no ACP shape: it is
//! answered `UserAnswer::Unavailable`, so its default applies.
//!
//! One session runs at a time; a second `session/new` or `session/load`
//! shuts the first down. The editor's `mcpServers` are not connected (the
//! core has no MCP client); they are passed on in
//! [`HostRequest::mcp_servers`] for a factory that can.
//!
//! [`UpdateEncoder`]: cosmos_llm_backend::acp::server::UpdateEncoder

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::time::Duration;

use cosmos_llm::{ContentBlock, ImageSource, Role};
use cosmos_llm_backend::acp::server::{
    approval_decision, approval_params, input_question, stop_reason, InputQuestion, UpdateEncoder,
};
use cosmos_llm_backend::acp::PermissionOutcome;
use cosmos_llm_backend::jsonrpc::{
    self, Incoming, RpcError, INTERNAL_ERROR, INVALID_PARAMS, INVALID_REQUEST, METHOD_NOT_FOUND,
};
use cosmos_llm_tool::human_input::{HumanInputRequest, UserAnswer};
use cosmos_llm_tool::{AgentEvent, ApprovalRequest};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::sync::mpsc::Receiver;

use super::{start, stop, CoreFactory, HostRequest};
use crate::core::CoreHandle;
use crate::error::{CoreError, Result};
use crate::policy::ApprovalMode;
use crate::protocol::{Event, Op};
use crate::record::DisplayItem;

/// The ACP protocol version served.
pub const ACP_PROTOCOL_VERSION: u32 = 1;

/// Settings for [`serve_acp`].
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct AcpHostOptions {
    /// `agentInfo.name`.
    pub agent_name: String,
    /// `agentInfo.version`.
    pub agent_version: String,
    /// How long a new core may take to say it is configured.
    pub ready_timeout: Duration,
    /// The workspace when `session/new` names none.
    pub default_cwd: Option<PathBuf>,
}

impl Default for AcpHostOptions {
    fn default() -> Self {
        Self {
            agent_name: "cosmos-llm".to_owned(),
            agent_version: env!("CARGO_PKG_VERSION").to_owned(),
            ready_timeout: Duration::from_secs(30),
            default_cwd: None,
        }
    }
}

/// Every approval mode, with its ACP id and label.
const MODES: &[(ApprovalMode, &str, &str)] = &[
    (ApprovalMode::ReadOnly, "read_only", "Read only"),
    (ApprovalMode::Ask, "ask", "Ask"),
    (ApprovalMode::AutoEdit, "auto_edit", "Auto edit"),
    (ApprovalMode::FullAuto, "full_auto", "Full auto"),
];

fn mode_id(mode: ApprovalMode) -> &'static str {
    MODES
        .iter()
        .find(|(m, _, _)| *m == mode)
        .map_or("ask", |(_, id, _)| id)
}

fn modes_wire(current: ApprovalMode) -> Value {
    json!({
        "currentModeId": mode_id(current),
        "availableModes": MODES.iter().map(|(_, id, name)| json!({"id": id, "name": name})).collect::<Vec<_>>(),
    })
}

/// A question we put to the editor and wait on.
enum Pending {
    Approval {
        call_id: String,
        tool: String,
    },
    Input {
        request_id: String,
        question: InputQuestion,
    },
}

struct Active {
    id: String,
    handle: CoreHandle,
    events: Receiver<Event>,
    backlog: VecDeque<Event>,
    encoder: UpdateEncoder,
    /// The running `session/prompt`'s request id.
    prompt: Option<Value>,
    last_error: Option<String>,
}

struct Server<'a, W> {
    out: W,
    factory: &'a dyn CoreFactory,
    opts: &'a AcpHostOptions,
    session: Option<Active>,
    next_id: u64,
    pending: HashMap<u64, Pending>,
}

/// Serves ACP on `input`/`output` until `input` closes. See the
/// [module docs](self).
///
/// # Errors
///
/// When writing `output` fails. Everything the editor gets wrong is
/// answered with a JSON-RPC error instead.
pub async fn serve_acp<R, W>(
    factory: &dyn CoreFactory,
    input: R,
    output: W,
    opts: &AcpHostOptions,
) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut lines = BufReader::new(input).lines();
    let mut s = Server {
        out: output,
        factory,
        opts,
        session: None,
        next_id: 0,
        pending: HashMap::new(),
    };
    loop {
        if let Some(ev) = s.session.as_mut().and_then(|a| a.backlog.pop_front()) {
            s.on_event(ev).await?;
            continue;
        }
        tokio::select! {
            line = lines.next_line() => match line {
                Ok(Some(l)) => s.on_line(&l).await?,
                Ok(None) | Err(_) => break,
            },
            ev = next_event(&mut s.session) => match ev {
                Some(ev) => s.on_event(ev).await?,
                None => s.core_gone().await?,
            },
        }
    }
    if let Some(mut a) = s.session.take() {
        stop(&a.handle, &mut a.events).await;
    }
    Ok(())
}

async fn next_event(session: &mut Option<Active>) -> Option<Event> {
    match session {
        Some(a) => a.events.recv().await,
        None => std::future::pending().await,
    }
}

fn io(e: std::io::Error) -> CoreError {
    CoreError::io("acp output", e)
}

fn str_param<'v>(params: &'v Value, key: &str) -> Option<&'v str> {
    params.get(key).and_then(Value::as_str)
}

/// ACP content blocks as ours. Images stay images; links and embedded
/// resources become text the model can read.
fn blocks_of(prompt: &[Value]) -> Vec<ContentBlock> {
    let mut out = Vec::new();
    for b in prompt {
        match str_param(b, "type") {
            Some("text") => out.push(ContentBlock::text(str_param(b, "text").unwrap_or_default())),
            Some("image") => match (str_param(b, "data"), str_param(b, "uri")) {
                (Some(data), _) => out.push(ContentBlock::Image {
                    source: ImageSource::Base64 {
                        media_type: str_param(b, "mimeType").unwrap_or("image/png").to_owned(),
                        data: data.to_owned(),
                    },
                }),
                (None, Some(uri)) => out.push(ContentBlock::image_url(uri)),
                _ => {}
            },
            Some("resource_link") => {
                let uri = str_param(b, "uri").unwrap_or_default();
                let name = str_param(b, "name").unwrap_or(uri);
                out.push(ContentBlock::text(format!("[{name}]({uri})")));
            }
            Some("resource") => {
                let r = b.get("resource").cloned().unwrap_or(Value::Null);
                let uri = str_param(&r, "uri").unwrap_or_default();
                match str_param(&r, "text") {
                    Some(text) => out.push(ContentBlock::text(format!(
                        "<resource uri=\"{uri}\">\n{text}\n</resource>"
                    ))),
                    None => out.push(ContentBlock::text(format!("[resource]({uri})"))),
                }
            }
            _ => {}
        }
    }
    out
}

impl<W: AsyncWrite + Unpin> Server<'_, W> {
    async fn write(&mut self, msg: &Value) -> Result<()> {
        let mut line = msg.to_string().into_bytes();
        line.push(b'\n');
        self.out.write_all(&line).await.map_err(io)?;
        self.out.flush().await.map_err(io)
    }

    async fn reply(&mut self, id: Value, result: Result<Value, RpcError>) -> Result<()> {
        let msg = match result {
            Ok(v) => jsonrpc::response(id, v),
            Err(e) => jsonrpc::error_response(id, e.code, &e.message),
        };
        self.write(&msg).await
    }

    async fn update(&mut self, update: Value) -> Result<()> {
        let Some(sid) = self.session.as_ref().map(|a| a.id.clone()) else {
            return Ok(());
        };
        self.write(&jsonrpc::notification(
            "session/update",
            json!({"sessionId": sid, "update": update}),
        ))
        .await
    }

    async fn ask(&mut self, method: &str, params: Value, pending: Pending) -> Result<()> {
        self.next_id += 1;
        let id = self.next_id;
        self.pending.insert(id, pending);
        self.write(&jsonrpc::request(id, method, params)).await
    }

    async fn on_line(&mut self, line: &str) -> Result<()> {
        if line.trim().is_empty() {
            return Ok(());
        }
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            return self
                .write(&jsonrpc::error_response(Value::Null, -32700, "parse error"))
                .await;
        };
        match jsonrpc::parse(v) {
            Incoming::Request { id, method, params } => {
                let r = self.on_request(&method, &params, id.clone()).await?;
                if let Some(r) = r {
                    self.reply(id, r).await?;
                }
            }
            Incoming::Notification { method, params } => {
                if method == "session/cancel" && self.is_session(&params) {
                    if let Some(a) = &self.session {
                        if a.prompt.is_some() {
                            let _ = a.handle.interrupt().await;
                        }
                    }
                }
            }
            Incoming::Response { id, result } => self.on_response(&id, result).await?,
            _ => {}
        }
        Ok(())
    }

    fn is_session(&self, params: &Value) -> bool {
        match (&self.session, str_param(params, "sessionId")) {
            (Some(a), Some(id)) => a.id == id,
            _ => false,
        }
    }

    /// Handles a request; `None` when the answer comes later.
    async fn on_request(
        &mut self,
        method: &str,
        params: &Value,
        id: Value,
    ) -> Result<Option<Result<Value, RpcError>>> {
        let bad = |code, m: &str| Ok(Some(Err(RpcError::new(code, m))));
        match method {
            "initialize" => Ok(Some(Ok(json!({
                "protocolVersion": ACP_PROTOCOL_VERSION,
                "agentCapabilities": {
                    "loadSession": true,
                    "promptCapabilities": {"image": true, "audio": false, "embeddedContext": true},
                    "mcpCapabilities": {"http": false, "sse": false},
                },
                "agentInfo": {"name": self.opts.agent_name, "version": self.opts.agent_version},
                "authMethods": [],
            })))),
            "authenticate" => Ok(Some(Ok(json!({})))),
            "session/new" | "session/load" => self.open(method, params).await.map(Some),
            "session/prompt" => {
                if !self.is_session(params) {
                    return bad(INVALID_PARAMS, "unknown sessionId");
                }
                let Some(a) = self.session.as_mut() else {
                    return bad(INVALID_PARAMS, "unknown sessionId");
                };
                if a.prompt.is_some() {
                    return bad(
                        INVALID_REQUEST,
                        "a prompt is already running in this session",
                    );
                }
                let blocks = blocks_of(
                    params
                        .get("prompt")
                        .and_then(Value::as_array)
                        .map_or(&[][..], Vec::as_slice),
                );
                if blocks.is_empty() {
                    return bad(INVALID_PARAMS, "the prompt has no content");
                }
                a.encoder.begin_prompt();
                a.last_error = None;
                if a.handle.send(Op::UserInput { blocks }).await.is_err() {
                    return bad(INTERNAL_ERROR, "the core has stopped");
                }
                a.prompt = Some(id);
                Ok(None)
            }
            "session/set_mode" => {
                let Some(mode) = str_param(params, "modeId")
                    .and_then(|m| MODES.iter().find(|(_, id, _)| *id == m))
                    .map(|(m, _, _)| *m)
                else {
                    return bad(INVALID_PARAMS, "unknown modeId");
                };
                self.op(params, Op::SetMode { mode }).await
            }
            "session/set_model" => match str_param(params, "modelId") {
                Some(m) => {
                    let op = Op::SetModel {
                        model: m.to_owned(),
                    };
                    self.op(params, op).await
                }
                None => bad(INVALID_PARAMS, "no modelId"),
            },
            "session/set_config_option" => {
                match (str_param(params, "configId"), str_param(params, "value")) {
                    (Some("model"), Some(m)) => {
                        let op = Op::SetModel {
                            model: m.to_owned(),
                        };
                        self.op(params, op).await
                    }
                    _ => bad(INVALID_PARAMS, "only the model option can be set"),
                }
            }
            other => bad(
                METHOD_NOT_FOUND,
                &format!("{other} is not offered by this agent"),
            ),
        }
    }

    async fn op(&mut self, params: &Value, op: Op) -> Result<Option<Result<Value, RpcError>>> {
        if !self.is_session(params) {
            return Ok(Some(Err(RpcError::new(
                INVALID_PARAMS,
                "unknown sessionId",
            ))));
        }
        let sent = match &self.session {
            Some(a) => a.handle.send(op).await.is_ok(),
            None => false,
        };
        Ok(Some(if sent {
            Ok(json!({}))
        } else {
            Err(RpcError::new(INTERNAL_ERROR, "the core has stopped"))
        }))
    }

    /// `session/new` and `session/load`.
    async fn open(&mut self, method: &str, params: &Value) -> Result<Result<Value, RpcError>> {
        let cwd = str_param(params, "cwd")
            .map(PathBuf::from)
            .or_else(|| self.opts.default_cwd.clone());
        let Some(cwd) = cwd else {
            return Ok(Err(RpcError::new(INVALID_PARAMS, "no cwd")));
        };
        let mut req = HostRequest::new(cwd);
        req.mcp_servers = params
            .get("mcpServers")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let loading = method == "session/load";
        if loading {
            match str_param(params, "sessionId") {
                Some(id) => req = req.resume(id),
                None => return Ok(Err(RpcError::new(INVALID_PARAMS, "no sessionId"))),
            }
        }
        if let Some(mut old) = self.session.take() {
            self.pending.clear();
            if let Some(id) = old.prompt.take() {
                let e = RpcError::new(INTERNAL_ERROR, "the session was replaced");
                self.reply(id, Err(e)).await?;
            }
            stop(&old.handle, &mut old.events).await;
        }
        let started = match start(self.factory, &req, self.opts.ready_timeout).await {
            Ok(s) => s,
            Err(e) => {
                let code = if matches!(e, CoreError::NoSuchSession(_)) {
                    INVALID_PARAMS
                } else {
                    INTERNAL_ERROR
                };
                return Ok(Err(RpcError::new(code, e.to_string())));
            }
        };
        let mode = started.mode;
        self.session = Some(Active {
            id: started.session_id.clone(),
            handle: started.handle,
            events: started.events,
            backlog: started.backlog,
            encoder: UpdateEncoder::new(),
            prompt: None,
            last_error: None,
        });
        if loading {
            for item in started.history.unwrap_or_default() {
                if let DisplayItem::Message { message, .. } = item {
                    let kind = match message.role {
                        Role::User => "user_message_chunk",
                        Role::Assistant => "agent_message_chunk",
                        _ => continue,
                    };
                    let text = message.text();
                    if !text.is_empty() {
                        self.update(json!({"sessionUpdate": kind, "content": {"type": "text", "text": text}}))
                            .await?;
                    }
                }
            }
            Ok(Ok(json!({"modes": modes_wire(mode)})))
        } else {
            Ok(Ok(
                json!({"sessionId": started.session_id, "modes": modes_wire(mode)}),
            ))
        }
    }

    async fn on_response(&mut self, id: &Value, result: Result<Value, RpcError>) -> Result<()> {
        let Some(pending) = id.as_u64().and_then(|i| self.pending.remove(&i)) else {
            return Ok(());
        };
        let outcome = result.map_or(PermissionOutcome::Cancelled, |v| {
            PermissionOutcome::from_wire(&v)
        });
        let Some(a) = &self.session else {
            return Ok(());
        };
        let _ = match pending {
            Pending::Approval { call_id, tool } => {
                a.handle
                    .approve(call_id, approval_decision(&outcome, &tool))
                    .await
            }
            Pending::Input {
                request_id,
                question,
            } => {
                a.handle
                    .respond_input(request_id, question.answer(&outcome))
                    .await
            }
        };
        Ok(())
    }

    async fn question(&mut self, request: HumanInputRequest) -> Result<()> {
        let Some(sid) = self.session.as_ref().map(|a| a.id.clone()) else {
            return Ok(());
        };
        match input_question(&sid, &request) {
            Some(q) => {
                let params = q.params.clone();
                let pending = Pending::Input {
                    request_id: request.id.clone(),
                    question: q,
                };
                self.ask("session/request_permission", params, pending)
                    .await
            }
            None => {
                if let Some(a) = &self.session {
                    let _ = a
                        .handle
                        .respond_input(request.id, UserAnswer::Unavailable)
                        .await;
                }
                Ok(())
            }
        }
    }

    async fn on_event(&mut self, ev: Event) -> Result<()> {
        match ev {
            Event::Agent(AgentEvent::InputRequested { request }) => self.question(request).await,
            Event::Subagent { inner, .. } => match *inner {
                AgentEvent::InputRequested { request } => self.question(request).await,
                _ => Ok(()),
            },
            Event::Agent(e) => {
                let updates = match self.session.as_mut() {
                    Some(a) => a.encoder.encode(&e),
                    None => Vec::new(),
                };
                for u in updates {
                    self.update(u).await?;
                }
                Ok(())
            }
            Event::ApprovalRequested {
                call_id,
                tool,
                input,
                preview,
                hints,
            } => {
                let Some(sid) = self.session.as_ref().map(|a| a.id.clone()) else {
                    return Ok(());
                };
                let mut req = ApprovalRequest::new(call_id.clone(), tool.clone(), input);
                req.preview = preview;
                req.hints = hints;
                let params = approval_params(&sid, &req);
                self.ask(
                    "session/request_permission",
                    params,
                    Pending::Approval { call_id, tool },
                )
                .await
            }
            Event::ModeChanged { mode } => {
                self.update(
                    json!({"sessionUpdate": "current_mode_update", "currentModeId": mode_id(mode)}),
                )
                .await
            }
            Event::Error { message, .. } => {
                if let Some(a) = self.session.as_mut() {
                    a.last_error = Some(message);
                }
                Ok(())
            }
            Event::RunFinished { reason, .. } => {
                let Some(a) = self.session.as_mut() else {
                    return Ok(());
                };
                let Some(id) = a.prompt.take() else {
                    return Ok(());
                };
                let usage = a.encoder.usage();
                let result = match stop_reason(reason) {
                    Some(sr) => {
                        let mut r = json!({"stopReason": sr});
                        if let Some(u) = usage {
                            r["usage"] = u;
                        }
                        Ok(r)
                    }
                    None => Err(RpcError::new(
                        INTERNAL_ERROR,
                        a.last_error
                            .clone()
                            .unwrap_or_else(|| "the run failed".into()),
                    )),
                };
                self.pending.clear();
                self.reply(id, result).await
            }
            _ => Ok(()),
        }
    }

    /// The core's event channel closed.
    async fn core_gone(&mut self) -> Result<()> {
        if let Some(mut a) = self.session.take() {
            if let Some(id) = a.prompt.take() {
                let message = a
                    .last_error
                    .take()
                    .unwrap_or_else(|| "the core stopped unexpectedly".into());
                self.reply(id, Err(RpcError::new(INTERNAL_ERROR, message)))
                    .await?;
            }
        }
        self.pending.clear();
        Ok(())
    }
}
