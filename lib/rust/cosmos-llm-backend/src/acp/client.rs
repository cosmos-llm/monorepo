//! One ACP session, start to finish, on a spawned agent.

use std::collections::VecDeque;
use std::path::Path;
use std::sync::Arc;

use cosmos_llm::{CancellationToken, FailureCategory};
use cosmos_llm_tool::{AgentEvent, ApprovalScope, Approver, Decision, TurnStop};
use serde_json::{json, Value};
use tokio::io::AsyncWriteExt;
use tokio::process::ChildStdin;
use tokio::sync::mpsc;
use tokio::time::Instant;

use super::permission::{
    choose_option, NoApprover, PermissionOption, PermissionOutcome, PermissionRecord,
    UnattendedApprover,
};
use super::{AcpSettings, PROTOCOL_VERSION};
use crate::framer::{Frame, JsonLines};
use crate::jsonrpc::{self as rpc, Incoming, RpcError, METHOD_NOT_FOUND};
use crate::launch::{Invocation, Posture, ProtocolTurn};
use crate::normalize::acp::AcpStream;
use crate::normalize::NormalizeOptions;
use crate::process::{spawn, BackendProcess};
use crate::run::{BackendError, RunOptions, RunOutcome};
use crate::steer::{next_message, SteerHandle, Steering};

/// Why a session stopped before the prompt returned.
#[derive(Debug)]
enum Halt {
    /// The agent answered a request with an error.
    Rpc(RpcError),
    /// The agent's answer made no sense.
    Protocol(String),
    /// stdout closed.
    Eof,
    /// The silence watchdog fired.
    Silent,
    /// A request ran past its timeout.
    TimedOut,
    /// Cancelled (by the token, or an approver's abort) and the grace
    /// period ran out, or nothing was running yet to cancel.
    Cancelled,
    /// Reading or writing the pipes failed.
    Io(std::io::Error),
}

enum Wake {
    Read(std::io::Result<usize>),
    Cancel,
    Timer,
    Steer(Option<String>),
}

struct Session<'a> {
    process: BackendProcess,
    stdin: Option<ChildStdin>,
    framer: JsonLines,
    queue: VecDeque<Value>,
    buf: Vec<u8>,
    next_id: u64,
    stream: AcpStream,
    events: &'a mpsc::Sender<AgentEvent>,
    settings: AcpSettings,
    cancel: CancellationToken,
    approver: Arc<dyn Approver>,
    grants: Vec<ApprovalScope>,
    records: Vec<PermissionRecord>,
    last_activity: Instant,
    stage: &'static str,
    /// `session/load` is replaying history: its updates are not this turn.
    replaying: bool,
    prompting: bool,
    /// The cancellation token fired.
    cancel_seen: bool,
    /// An approver answered `Abort`.
    aborted: bool,
    /// The run failed mid-prompt; reported once the prompt returns.
    failure: Option<String>,
    grace_until: Option<Instant>,
    resumed: Option<bool>,
    steer: Option<SteerHandle>,
    /// The spec's [`Steering::Rpc`] method.
    steer_method: Option<String>,
    /// Open while the prompt runs.
    steer_rx: Option<mpsc::UnboundedReceiver<String>>,
}

/// Runs one turn on an ACP agent. See the [module docs](super).
pub(crate) async fn run(
    inv: &Invocation,
    options: RunOptions,
    events: mpsc::Sender<AgentEvent>,
) -> Result<RunOutcome, BackendError> {
    let turn = inv.protocol.clone().ok_or_else(|| {
        BackendError::Protocol(format!(
            "{}: an ACP invocation needs a protocol turn (prompt_delivery [protocol])",
            inv.backend
        ))
    })?;
    let norm = NormalizeOptions::new(inv.backend.clone())
        .tool_names(options.tool_names.clone().unwrap_or_default())
        .emit_raw(options.emit_raw);
    let approver: Arc<dyn Approver> = match (options.approver.clone(), turn.posture) {
        (Some(a), _) => a,
        (None, Posture::Unattended) => Arc::new(UnattendedApprover),
        (None, _) => Arc::new(NoApprover),
    };
    let steer_method = match &inv.steering {
        Steering::Rpc { method } => Some(method.clone()),
        _ => None,
    };
    if let (Some(h), None) = (&options.steer, &steer_method) {
        h.unsupported();
    }
    let mut process = spawn(inv).await?;
    let stdin = process.take_stdin();
    let mut s = Session {
        process,
        stdin,
        framer: JsonLines::new(),
        queue: VecDeque::new(),
        buf: vec![0u8; 16 * 1024],
        next_id: 0,
        stream: AcpStream::new(norm),
        events: &events,
        settings: options.acp,
        cancel: options.cancel.clone().unwrap_or_default(),
        approver,
        grants: Vec::new(),
        records: Vec::new(),
        last_activity: Instant::now(),
        stage: "initialize",
        replaying: false,
        prompting: false,
        cancel_seen: false,
        aborted: false,
        failure: None,
        grace_until: None,
        resumed: None,
        steer: options.steer.clone(),
        steer_method,
        steer_rx: None,
    };

    let halt = s.drive(&turn, &inv.cwd).await.err();
    if halt.is_some() {
        s.process.kill().await;
    }
    let Session {
        process,
        stdin,
        mut stream,
        settings,
        records,
        stage,
        cancel_seen,
        aborted,
        failure,
        resumed,
        ..
    } = s;
    // Closing stdin tells the agent we are done.
    drop(stdin);
    let exit = process.wait_or_kill(Some(settings.grace())).await?;

    if let Some(halt) = halt {
        let backend = stream.backend().to_owned();
        match (halt, failure) {
            (_, Some(message)) => stream.fail(message, false),
            (Halt::Cancelled, None) if aborted && !cancel_seen => {
                stream.prompt_finished(&json!({}), Some(TurnStop::Aborted));
            }
            (Halt::Cancelled, None) => stream.interrupt(),
            (halt, None) => {
                let (message, retry) = describe(&backend, stage, halt, &exit.stderr_tail);
                stream.fail(message, retry);
            }
        }
    }
    send(&events, stream.take()).await;

    Ok(RunOutcome {
        exit,
        session_id: stream.session_id().map(str::to_owned),
        completed: stream.ended(),
        failed: stream.errored(),
        interrupted: cancel_seen,
        resumed,
        resume_rejected: false,
        approvals: records,
    })
}

/// The `Error` message for a halt, and whether it is worth retrying.
fn describe(backend: &str, stage: &str, halt: Halt, stderr: &str) -> (String, bool) {
    let tail = stderr.trim();
    let with_tail = |m: String| {
        if tail.is_empty() {
            m
        } else {
            format!("{m}: {tail}")
        }
    };
    match halt {
        Halt::Rpc(e) => {
            let retry = transient(&e.message);
            (format!("{backend} {stage} failed: {e}"), retry)
        }
        Halt::Protocol(m) => (format!("{backend} {stage}: {m}"), false),
        Halt::Eof => (with_tail(format!("{backend} exited during {stage}")), false),
        Halt::Silent => (
            format!("{backend} printed nothing for too long during {stage} (idle timeout)"),
            true,
        ),
        Halt::TimedOut => (format!("{backend} {stage} timed out"), true),
        Halt::Cancelled => (format!("{backend} {stage} was cancelled"), false),
        Halt::Io(e) => (with_tail(format!("{backend} {stage}: {e}")), false),
    }
}

/// Whether the provider-error pattern table calls the message transient.
fn transient(message: &str) -> bool {
    use FailureCategory as C;
    cosmos_llm::classify_text(message).is_some_and(|r| {
        matches!(
            r.category,
            C::RateLimit | C::Server | C::Timeout | C::Network | C::Streaming
        )
    })
}

async fn send(tx: &mpsc::Sender<AgentEvent>, events: Vec<AgentEvent>) {
    for e in events {
        let _ = tx.send(e).await;
    }
}

fn denial_text(reason: Option<&String>) -> String {
    match reason {
        Some(r) => format!("User denied: {r}"),
        None => "User denied this tool call.".to_owned(),
    }
}

/// An image as a `resource_link` content block.
fn resource_link(cwd: &Path, image: &Path) -> Value {
    let path = if image.is_absolute() {
        image.to_path_buf()
    } else {
        cwd.join(image)
    };
    let name = path
        .file_name()
        .map_or_else(|| "image".to_owned(), |n| n.to_string_lossy().into_owned());
    let mime = match path
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("png") => Some("image/png"),
        Some("jpg" | "jpeg") => Some("image/jpeg"),
        Some("gif") => Some("image/gif"),
        Some("webp") => Some("image/webp"),
        _ => None,
    };
    let mut block = json!({
        "type": "resource_link",
        "uri": format!("file://{}", path.to_string_lossy()),
        "name": name,
    });
    if let Some(m) = mime {
        block["mimeType"] = Value::String(m.to_owned());
    }
    block
}

impl Session<'_> {
    async fn drive(&mut self, turn: &ProtocolTurn, cwd: &Path) -> Result<(), Halt> {
        let init = self
            .call(
                "initialize",
                json!({
                    "protocolVersion": PROTOCOL_VERSION,
                    "clientCapabilities": {
                        "fs": {"readTextFile": false, "writeTextFile": false},
                        "terminal": false
                    },
                    "clientInfo": {"name": "cosmos-llm-backend", "version": env!("CARGO_PKG_VERSION")}
                }),
                true,
            )
            .await?;
        let can_load = init
            .get("agentCapabilities")
            .and_then(|c| c.get("loadSession"))
            .and_then(Value::as_bool)
            .unwrap_or(false);

        let cwd_text = cwd.to_string_lossy().into_owned();
        let mut loaded = None;
        if let (Some(id), true) = (&turn.resume_session_id, can_load) {
            self.stage = "session/load";
            self.replaying = true;
            let r = self
                .call(
                    "session/load",
                    json!({"sessionId": id, "cwd": cwd_text, "mcpServers": turn.mcp_servers}),
                    true,
                )
                .await;
            self.replaying = false;
            match r {
                Ok(_) => loaded = Some(id.clone()),
                // The agent refused this session (it does not know it, or
                // it expired): start a new one, as for an agent that cannot
                // load at all. Anything else (timeout, EOF) still halts.
                Err(Halt::Rpc(_)) => {}
                Err(other) => return Err(other),
            }
        }
        let session_id = if let Some(id) = loaded {
            self.resumed = Some(true);
            id
        } else {
            self.stage = "session/new";
            let r = self
                .call(
                    "session/new",
                    json!({"cwd": cwd_text, "mcpServers": turn.mcp_servers}),
                    true,
                )
                .await?;
            if turn.resume_session_id.is_some() {
                self.resumed = Some(false);
            }
            r.get("sessionId")
                .and_then(Value::as_str)
                .ok_or_else(|| Halt::Protocol("no sessionId in the response".into()))?
                .to_owned()
        };
        self.stream.set_session_id(&session_id);
        // The new session never saw the conversation: send the prompt that
        // carries it, when the caller gave one.
        let text = match (&turn.fallback_prompt, self.resumed) {
            (Some(full), Some(false)) => {
                self.flush().await;
                let _ = self
                    .events
                    .send(AgentEvent::SessionReseeded {
                        backend: self.stream.backend().to_owned(),
                        reasons: vec!["resume_rejected".to_owned()],
                    })
                    .await;
                full.as_str()
            }
            _ => turn.prompt.as_str(),
        };

        if let Some(model) = &turn.model {
            self.stage = "model selection";
            self.set_model(&session_id, model).await?;
        }

        self.stage = "session/prompt";
        let mut prompt = vec![json!({"type": "text", "text": text})];
        prompt.extend(turn.images.iter().map(|i| resource_link(cwd, i)));
        self.stream.begin_prompt();
        self.flush().await;
        self.prompting = true;
        if let (Some(h), Some(_)) = (&self.steer, &self.steer_method) {
            self.steer_rx = Some(h.open());
        }
        let result = self
            .call(
                "session/prompt",
                json!({"sessionId": session_id, "prompt": prompt}),
                false,
            )
            .await;
        self.prompting = false;
        self.steer_rx = None;
        if let Some(h) = &self.steer {
            h.close();
        }
        let result = result?;

        if let Some(message) = self.failure.take() {
            self.stream.fail(message, false);
        } else {
            let stop = if self.aborted && !self.cancel_seen {
                Some(TurnStop::Aborted)
            } else if self.cancel_seen {
                Some(TurnStop::Interrupted)
            } else {
                None
            };
            self.stream.prompt_finished(&result, stop);
        }
        self.flush().await;
        Ok(())
    }

    async fn set_model(&mut self, session_id: &str, model: &str) -> Result<(), Halt> {
        let first = match self
            .call(
                "session/set_config_option",
                json!({"sessionId": session_id, "configId": "model", "value": model}),
                true,
            )
            .await
        {
            Ok(_) => return Ok(()),
            Err(Halt::Rpc(e)) => e,
            Err(other) => return Err(other),
        };
        match self
            .call(
                "session/set_model",
                json!({"sessionId": session_id, "modelId": model}),
                true,
            )
            .await
        {
            Ok(_) => Ok(()),
            Err(Halt::Rpc(second)) => Err(Halt::Rpc(RpcError::new(
                second.code,
                format!(
                    "could not select model {model:?}: set_config_option: {}; set_model: {}",
                    first.message, second.message
                ),
            ))),
            Err(other) => Err(other),
        }
    }

    /// Sends a request and handles everything the agent sends until its
    /// response arrives. `timed` applies the request timeout.
    async fn call(&mut self, method: &str, params: Value, timed: bool) -> Result<Value, Halt> {
        self.next_id += 1;
        let id = self.next_id;
        self.write(&rpc::request(id, method, params)).await?;
        let deadline = if timed {
            self.settings.request().map(|d| Instant::now() + d)
        } else {
            None
        };
        loop {
            let msg = self.next(deadline).await?;
            match rpc::parse(msg) {
                Incoming::Response { id: rid, result } if rid.as_u64() == Some(id) => {
                    return result.map_err(Halt::Rpc);
                }
                // A late answer to a request that already timed out.
                Incoming::Response { .. } => {}
                Incoming::Notification { method, params } => self.notification(&method, params),
                Incoming::Request { id, method, params } => {
                    self.request(id, &method, params).await?;
                }
                Incoming::Other(v) => self.stream.raw(v),
            }
            self.flush().await;
        }
    }

    /// The next message, watching the clock and the cancellation token.
    async fn next(&mut self, deadline: Option<Instant>) -> Result<Value, Halt> {
        loop {
            if let Some(v) = self.queue.pop_front() {
                return Ok(v);
            }
            let silence = self.settings.silence().map(|d| self.last_activity + d);
            let wake = [deadline, silence, self.grace_until]
                .into_iter()
                .flatten()
                .min();
            let woke = {
                let read = self.process.read(&mut self.buf);
                let cancelled = self.cancel.cancelled();
                let timer = tokio::time::sleep_until(wake.unwrap_or_else(Instant::now));
                let steer = next_message(&mut self.steer_rx);
                tokio::select! {
                    r = read => Wake::Read(r),
                    () = cancelled, if !self.cancel_seen => Wake::Cancel,
                    () = timer, if wake.is_some() => Wake::Timer,
                    m = steer, if self.prompting => Wake::Steer(m),
                }
            };
            match woke {
                Wake::Read(Err(e)) => return Err(Halt::Io(e)),
                Wake::Read(Ok(0)) => {
                    let rest = self.framer.finish();
                    self.enqueue(rest);
                    return self.queue.pop_front().ok_or(Halt::Eof);
                }
                Wake::Read(Ok(n)) => {
                    self.last_activity = Instant::now();
                    let frames = self.framer.push(&self.buf[..n]);
                    self.enqueue(frames);
                }
                Wake::Cancel => {
                    self.cancel_seen = true;
                    if !self.request_cancel().await? {
                        return Err(Halt::Cancelled);
                    }
                }
                Wake::Steer(Some(text)) => self.steer_send(text).await?,
                Wake::Steer(None) => self.steer_rx = None,
                Wake::Timer => {
                    let now = Instant::now();
                    if self.grace_until.is_some_and(|g| now >= g) {
                        return Err(Halt::Cancelled);
                    }
                    if deadline.is_some_and(|d| now >= d) {
                        return Err(Halt::TimedOut);
                    }
                    if silence.is_some_and(|s| now >= s) {
                        return Err(Halt::Silent);
                    }
                }
            }
        }
    }

    /// Sends a steered message as the spec's steering request. Its answer
    /// is not waited for: like a late response, it is ignored when it comes.
    async fn steer_send(&mut self, text: String) -> Result<(), Halt> {
        let (Some(method), Some(sid)) = (
            self.steer_method.clone(),
            self.stream.session_id().map(str::to_owned),
        ) else {
            return Ok(());
        };
        self.next_id += 1;
        let params = json!({"sessionId": sid, "prompt": [{"type": "text", "text": text}]});
        self.write(&rpc::request(self.next_id, &method, params))
            .await?;
        self.flush().await;
        send(self.events, vec![AgentEvent::InputDelivered { text }]).await;
        Ok(())
    }

    fn enqueue(&mut self, frames: Vec<Frame>) {
        for f in frames {
            match f {
                Frame::Json(v) => self.queue.push_back(v),
                Frame::Text(t) if t.trim().is_empty() => {}
                Frame::Text(t) => self.stream.raw(Value::String(t)),
            }
        }
    }

    /// Sends `session/cancel` once, if a prompt is running, and starts the
    /// grace period. Returns whether there was a prompt to cancel.
    async fn request_cancel(&mut self) -> Result<bool, Halt> {
        if !self.prompting {
            return Ok(false);
        }
        if self.grace_until.is_none() {
            if let Some(sid) = self.stream.session_id().map(str::to_owned) {
                self.write(&rpc::notification(
                    "session/cancel",
                    json!({"sessionId": sid}),
                ))
                .await?;
            }
            self.grace_until = Some(Instant::now() + self.settings.grace());
        }
        Ok(true)
    }

    fn notification(&mut self, method: &str, params: Value) {
        match (method, params.get("update")) {
            ("session/update", Some(_)) if self.replaying => {}
            ("session/update", Some(update)) => self.stream.update(update),
            _ => self.stream.raw(json!({"method": method, "params": params})),
        }
    }

    async fn request(&mut self, id: Value, method: &str, params: Value) -> Result<(), Halt> {
        if method == "session/request_permission" {
            return self.permission(id, params).await;
        }
        let message = format!("{method} is not offered by this client");
        self.write(&rpc::error_response(id, METHOD_NOT_FOUND, &message))
            .await
    }

    async fn permission(&mut self, id: Value, params: Value) -> Result<(), Halt> {
        let options: Vec<PermissionOption> = params
            .get("options")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(PermissionOption::from_wire).collect())
            .unwrap_or_default();
        let tool_call = params.get("toolCall").cloned().unwrap_or_else(|| json!({}));
        let req = self.stream.permission(&tool_call);
        let call_id = req.call_id.clone();
        self.flush().await;

        let ending = self.cancel_seen || self.aborted || self.failure.is_some();
        let (decision, asked) = if ending {
            (Decision::Abort, false)
        } else if self
            .grants
            .iter()
            .any(|g| g.covers(&req.tool, &req.input, &req.hints))
        {
            (Decision::Allow, false)
        } else {
            self.stream.approval_requested(req.clone());
            self.flush().await;
            let answer = {
                let check = self.approver.check(&req);
                tokio::select! {
                    biased;
                    () = self.cancel.cancelled() => None,
                    d = check => Some(d),
                }
            };
            // We were waiting on ourselves, not the agent.
            self.last_activity = Instant::now();
            let decision = answer.unwrap_or_else(|| {
                self.cancel_seen = true;
                Decision::Abort
            });
            self.stream.approval_resolved(&call_id, decision.clone());
            self.flush().await;
            (decision, true)
        };

        if let Decision::AllowAlways { scope } = &decision {
            self.grants.push(scope.clone());
        }
        let (outcome, failure) = match choose_option(&decision, &options) {
            Some(o) => (o, None),
            None => {
                let offered: Vec<&str> = options.iter().map(|o| o.option_id.as_str()).collect();
                (
                    PermissionOutcome::Cancelled,
                    Some(format!(
                        "{} offered no permission option matching {decision:?} for {} (offered: {offered:?})",
                        self.stream.backend(),
                        req.tool
                    )),
                )
            }
        };
        self.write(&rpc::response(id, outcome.to_wire())).await?;

        if let Decision::Deny { reason } = &decision {
            self.stream.denied(&call_id, denial_text(reason.as_ref()));
        }
        if asked && decision == Decision::Abort && !self.cancel_seen {
            self.aborted = true;
        }
        if failure.is_some() && self.failure.is_none() {
            self.failure.clone_from(&failure);
        }
        if outcome == PermissionOutcome::Cancelled {
            self.request_cancel().await?;
        }
        self.records.push(PermissionRecord {
            call_id,
            tool: req.tool,
            options,
            decision,
            asked,
            outcome,
            failure,
        });
        Ok(())
    }

    async fn write(&mut self, msg: &Value) -> Result<(), Halt> {
        let Some(stdin) = self.stdin.as_mut() else {
            return Err(Halt::Io(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "the agent's stdin is closed",
            )));
        };
        let mut line = msg.to_string().into_bytes();
        line.push(b'\n');
        stdin.write_all(&line).await.map_err(Halt::Io)?;
        stdin.flush().await.map_err(Halt::Io)
    }

    async fn flush(&mut self) {
        send(self.events, self.stream.take()).await;
    }
}
