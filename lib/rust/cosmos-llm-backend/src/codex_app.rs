//! A driver for `codex app-server`: Codex's JSON-RPC protocol over stdio.
//!
//! The app-server is the protocol Codex's own IDE extensions use. Over
//! `exec --json` it adds structured approvals, streaming deltas, patch
//! previews and resumable threads. A spec only says how to start it:
//!
//! ```json
//! {"id": "codex-app-server", "bins": ["codex"],
//!  "args": [{"args": ["app-server"]}],
//!  "prompt_delivery": {"methods": ["protocol"]},
//!  "stream_format": "codex_app_server", "approvals": "routed"}
//! ```
//!
//! [`crate::run()`] then does, for that spec:
//!
//! 1. `initialize` and `initialized`. The server's version is read from its
//!    `userAgent`; from 0.123.0 on, threads ask for patch previews
//!    (`features.apply_patch_streaming_events`).
//! 2. `thread/resume` when the turn resumes a thread, otherwise (or when
//!    the resume is refused) `thread/start`. A thread the server says is
//!    *archived* is unarchived (`thread/unarchive`, within
//!    [`DriverSettings::unarchive_timeout_ms`]) and resumed once more; if
//!    that fails too the driver gives up on it and starts a new thread,
//!    seeded with [`ProtocolTurn::fallback_prompt`] after an
//!    `AgentEvent::SessionReseeded`, as the ACP client does.
//! 3. `turn/start` with a text input and a `localImage` per image. Its
//!    notifications become `AgentEvent`s (see
//!    [`crate::normalize`]); `turn/completed` ends the run.
//! 4. On cancellation, `turn/interrupt`; the process is shut down if the
//!    turn has not ended within [`DriverSettings::cancel_grace_ms`].
//! 5. Shutdown by the rules in [`crate::driver`].
//!
//! ## Posture and approvals
//!
//! | Posture | `approvalPolicy` | `sandbox` |
//! |---|---|---|
//! | [`Posture::Supervised`] | `untrusted` | `workspace-write` |
//! | [`Posture::Unattended`] | `never` | `danger-full-access` |
//!
//! A supervised thread sends `item/commandExecution/requestApproval` and
//! `item/fileChange/requestApproval`. Each goes to
//! [`RunOptions::approver`] as an `ApprovalRequest` with
//! [`ToolOrigin::Backend`](cosmos_llm_tool::ToolOrigin::Backend), between
//! `ApprovalRequested` and `ApprovalResolved` events, and the [`Decision`]
//! goes back as Codex's own (`Allow` → `accept`, `AllowAlways` →
//! `acceptForSession`, `Deny` → `decline`, `Abort` → `cancel`). Without an
//! approver a supervised call is declined. Every other server request
//! (permission escalation, user input, MCP elicitation) is refused with
//! JSON-RPC `-32601`, so nothing waits on an answer that never comes.
//!
//! [`RunOptions::approver`]: crate::RunOptions::approver
//! [`DriverSettings::unarchive_timeout_ms`]: crate::DriverSettings::unarchive_timeout_ms
//! [`DriverSettings::cancel_grace_ms`]: crate::DriverSettings::cancel_grace_ms

use std::path::Path;
use std::sync::Arc;

use cosmos_llm_tool::{AgentEvent, Approver, Decision};
use futures_util::future::BoxFuture;
use serde_json::{json, Value};
use tokio::sync::mpsc;
use tokio::time::Instant;

use crate::driver::{describe, send, Got, Halt, Wire};
use crate::jsonrpc::{self, Incoming, RpcError, METHOD_NOT_FOUND};
use crate::launch::{Invocation, Posture, ProtocolTurn};
use crate::normalize::codex_app::CodexAppStream;
use crate::normalize::NormalizeOptions;
use crate::process::spawn;
use crate::run::{BackendError, RunOptions, RunOutcome};

/// The first server version that streams patch previews.
pub const PATCH_PREVIEW_VERSION: (u64, u64, u64) = (0, 123, 0);

/// The server version in an `initialize` result's `userAgent`
/// (`codex_cli_rs/0.153.4 (Linux ...) ...`).
///
/// ```
/// use cosmos_llm_backend::codex_app::server_version;
///
/// assert_eq!(server_version("codex_cli_rs/0.153.4 (Linux 6.6) vscode/1.0"), Some((0, 153, 4)));
/// assert_eq!(server_version("unknown"), None);
/// ```
pub fn server_version(user_agent: &str) -> Option<(u64, u64, u64)> {
    let first = user_agent.split_whitespace().next()?;
    let (_, version) = first.split_once('/')?;
    let core = version.split(['+', '-']).next()?;
    let mut parts = core.split('.').map(|p| p.parse::<u64>().ok());
    Some((parts.next()??, parts.next()??, parts.next()??))
}

/// Codex's answer for one of our decisions.
///
/// ```
/// use cosmos_llm_backend::codex_app::decision_wire;
/// use cosmos_llm_tool::Decision;
///
/// assert_eq!(decision_wire(&Decision::Allow), "accept");
/// assert_eq!(decision_wire(&Decision::deny("no")), "decline");
/// assert_eq!(decision_wire(&Decision::Abort), "cancel");
/// ```
pub fn decision_wire(decision: &Decision) -> &'static str {
    match decision {
        Decision::Allow => "accept",
        Decision::AllowAlways { .. } => "acceptForSession",
        Decision::Abort => "cancel",
        _ => "decline",
    }
}

/// Allows every call: what an unattended run answers if it is asked at
/// all (its threads never ask).
struct AllowAll;

impl Approver for AllowAll {
    fn check<'a>(&'a self, _req: &'a cosmos_llm_tool::ApprovalRequest) -> BoxFuture<'a, Decision> {
        Box::pin(async { Decision::Allow })
    }
}

/// Declines every call: a supervised run with no approver.
struct DeclineAll;

impl Approver for DeclineAll {
    fn check<'a>(&'a self, _req: &'a cosmos_llm_tool::ApprovalRequest) -> BoxFuture<'a, Decision> {
        Box::pin(async {
            Decision::deny("no approver is configured for this supervised Codex run")
        })
    }
}

struct Session<'a> {
    wire: Wire,
    stream: CodexAppStream,
    events: &'a mpsc::Sender<AgentEvent>,
    approver: Arc<dyn Approver>,
    next_id: u64,
    stage: &'static str,
    thread_id: Option<String>,
    resumed: Option<bool>,
    /// An approver answered `Abort`.
    aborted: bool,
    /// When the interrupted turn must have ended.
    grace_until: Option<Instant>,
    unarchives: u32,
}

/// Runs one turn on `codex app-server`. See the [module docs](self).
pub(crate) async fn run(
    inv: &Invocation,
    options: RunOptions,
    events: mpsc::Sender<AgentEvent>,
) -> Result<RunOutcome, BackendError> {
    let turn = inv.protocol.clone().ok_or_else(|| {
        BackendError::Protocol(format!(
            "{}: a codex app-server invocation needs a protocol turn (prompt_delivery [protocol])",
            inv.backend
        ))
    })?;
    if let Some(h) = &options.steer {
        h.unsupported();
    }
    let norm = NormalizeOptions::new(inv.backend.clone())
        .tool_names(options.tool_names.clone().unwrap_or_default())
        .emit_raw(options.emit_raw);
    let approver: Arc<dyn Approver> = match (options.approver.clone(), turn.posture) {
        (Some(a), _) => a,
        (None, Posture::Unattended) => Arc::new(AllowAll),
        (None, _) => Arc::new(DeclineAll),
    };
    let process = spawn(inv).await?;
    let cancel = options.cancel.clone().unwrap_or_default();
    let mut s = Session {
        wire: Wire::new(process, options.driver, cancel),
        stream: CodexAppStream::new(norm),
        events: &events,
        approver,
        next_id: 0,
        stage: "initialize",
        thread_id: None,
        resumed: None,
        aborted: false,
        grace_until: None,
        unarchives: 0,
    };

    let halt = s.drive(&turn, &inv.cwd).await.err();
    let Session {
        wire,
        mut stream,
        stage,
        resumed,
        ..
    } = s;
    let cancelled = wire.cancelled();
    let exit = match &halt {
        // The server is wedged or gone: no point waiting on it.
        Some(Halt::Silent | Halt::TimedOut | Halt::Io(_) | Halt::Protocol(_)) => {
            wire.kill().await?
        }
        _ => wire.shutdown().await?,
    };
    if let Some(halt) = halt {
        match halt {
            Halt::Cancelled => stream.interrupt(),
            halt => {
                let (message, retry) = describe(stream.backend(), stage, halt, &exit.stderr_tail);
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
        interrupted: cancelled,
        resumed,
        resume_rejected: false,
        #[cfg(feature = "acp")]
        approvals: Vec::new(),
    })
}

fn thread_of(result: &Value) -> Option<String> {
    result
        .get("thread")
        .and_then(|t| t.get("id"))
        .and_then(Value::as_str)
        .map(str::to_owned)
}

impl Session<'_> {
    async fn drive(&mut self, turn: &ProtocolTurn, cwd: &Path) -> Result<(), Halt> {
        let init = self
            .call(
                "initialize",
                json!({
                    "clientInfo": {
                        "name": "cosmos-llm-backend",
                        "title": "cosmos-llm",
                        "version": env!("CARGO_PKG_VERSION"),
                    },
                    "capabilities": null,
                }),
                self.request_deadline(),
            )
            .await?;
        self.notify("initialized", json!({})).await?;
        let version = init
            .get("userAgent")
            .and_then(Value::as_str)
            .and_then(server_version);

        let (policy, sandbox) = match turn.posture {
            Posture::Unattended => ("never", "danger-full-access"),
            _ => ("untrusted", "workspace-write"),
        };
        let mut params = json!({
            "cwd": cwd.to_string_lossy(),
            "approvalPolicy": policy,
            "sandbox": sandbox,
        });
        if let Some(m) = &turn.model {
            params["model"] = Value::String(m.clone());
        }
        if version.is_some_and(|v| v >= PATCH_PREVIEW_VERSION) {
            params["config"] = json!({"features.apply_patch_streaming_events": true});
        }

        if let Some(id) = &turn.resume_session_id {
            self.stage = "thread/resume";
            match self.resume(id, &params).await? {
                Some(thread) => {
                    self.resumed = Some(true);
                    self.thread_id = Some(thread);
                }
                None => self.resumed = Some(false),
            }
        }
        if self.thread_id.is_none() {
            self.stage = "thread/start";
            let r = self
                .call("thread/start", params.clone(), self.request_deadline())
                .await?;
            let thread = thread_of(&r)
                .ok_or_else(|| Halt::Protocol("no thread id in the response".into()))?;
            self.thread_id = Some(thread);
        }
        let thread = self.thread_id.clone().unwrap_or_default();
        self.stream.set_session_id(&thread);

        let text = match (&turn.fallback_prompt, self.resumed) {
            (Some(full), Some(false)) => {
                self.flush().await;
                send(
                    self.events,
                    vec![AgentEvent::SessionReseeded {
                        backend: self.stream.backend().to_owned(),
                        reasons: vec!["resume_rejected".to_owned()],
                    }],
                )
                .await;
                full.clone()
            }
            _ => turn.prompt.clone(),
        };
        let mut input = vec![json!({"type": "text", "text": text, "text_elements": []})];
        input.extend(turn.images.iter().map(|i| {
            let path = if i.is_absolute() {
                i.clone()
            } else {
                cwd.join(i)
            };
            json!({"type": "localImage", "path": path.to_string_lossy()})
        }));
        let mut start = json!({"threadId": thread, "input": input, "summary": "auto"});
        if let Some(m) = &turn.model {
            start["model"] = Value::String(m.clone());
        }

        self.stage = "turn/start";
        let r = self.call("turn/start", start, None).await?;
        if let Some(id) = r
            .get("turn")
            .and_then(|t| t.get("id"))
            .and_then(Value::as_str)
        {
            if self.stream.turn_id().is_none() {
                let id = id.to_owned();
                self.stream.set_turn_id(&id);
            }
        }
        self.stage = "the turn";
        while !self.stream.ended() {
            let got = self.wire.next(self.grace_until, None).await;
            self.handle(got, None).await?;
            self.flush().await;
        }
        self.flush().await;
        Ok(())
    }

    /// Resumes `id`, unarchiving it once if the server says it is archived.
    /// `None` when the thread cannot be resumed.
    async fn resume(&mut self, id: &str, params: &Value) -> Result<Option<String>, Halt> {
        let mut p = params.clone();
        p["threadId"] = Value::String(id.to_owned());
        loop {
            match self
                .call("thread/resume", p.clone(), self.request_deadline())
                .await
            {
                Ok(r) => return Ok(thread_of(&r).or_else(|| Some(id.to_owned()))),
                Err(Halt::Rpc(e)) if is_archived(&e) && self.unarchives == 0 => {
                    self.unarchives += 1;
                    self.stage = "thread/unarchive";
                    let deadline = Some(Instant::now() + self.wire.settings().unarchive());
                    match self
                        .call("thread/unarchive", json!({"threadId": id}), deadline)
                        .await
                    {
                        Ok(_) => self.stage = "thread/resume",
                        // Refused or too slow: give the thread up.
                        Err(Halt::Rpc(_) | Halt::TimedOut) => return Ok(None),
                        Err(other) => return Err(other),
                    }
                }
                Err(Halt::Rpc(_)) => return Ok(None),
                Err(other) => return Err(other),
            }
        }
    }

    fn request_deadline(&self) -> Option<Instant> {
        self.wire.settings().request().map(|d| Instant::now() + d)
    }

    async fn notify(&mut self, method: &str, params: Value) -> Result<(), Halt> {
        Ok(self
            .wire
            .write(&jsonrpc::notification(method, params))
            .await?)
    }

    /// Sends a request and handles everything until its response.
    async fn call(
        &mut self,
        method: &str,
        params: Value,
        deadline: Option<Instant>,
    ) -> Result<Value, Halt> {
        self.next_id += 1;
        let id = self.next_id;
        self.wire
            .write(&jsonrpc::request(id, method, params))
            .await?;
        loop {
            let wake = [deadline, self.grace_until].into_iter().flatten().min();
            let got = self.wire.next(wake, None).await;
            if let Some(result) = self.handle(got, Some(id)).await? {
                self.flush().await;
                return result.map_err(Halt::Rpc);
            }
            self.flush().await;
            if deadline.is_some_and(|d| Instant::now() >= d) {
                return Err(Halt::TimedOut);
            }
        }
    }

    /// Handles one thing from the wire; returns the response to `waiting`
    /// when it is that.
    async fn handle(
        &mut self,
        got: Got,
        waiting: Option<u64>,
    ) -> Result<Option<Result<Value, RpcError>>, Halt> {
        match got {
            Got::Msg(v) => match jsonrpc::parse(v) {
                Incoming::Response { id, result }
                    if waiting.is_some() && id.as_u64() == waiting =>
                {
                    return Ok(Some(result));
                }
                // A late answer, or the answer to `turn/interrupt`.
                Incoming::Response { .. } => {}
                Incoming::Notification { method, params } => {
                    self.stream.notification(&method, &params);
                }
                Incoming::Request { id, method, params } => {
                    self.request(id, &method, &params).await?;
                }
                Incoming::Other(v) => self.stream.raw(v),
            },
            Got::Text(t) => self.stream.raw(Value::String(t)),
            Got::Eof => return Err(Halt::Eof),
            Got::Io(e) => return Err(Halt::Io(e)),
            Got::Silent => return Err(Halt::Silent),
            Got::Cancel => self.interrupt().await?,
            Got::Steer(_) => {}
            Got::Deadline => {
                if self.grace_until.is_some_and(|g| Instant::now() >= g) {
                    return Err(Halt::Cancelled);
                }
            }
        }
        Ok(None)
    }

    /// Asks the server to stop the turn, once, and starts the grace period.
    async fn interrupt(&mut self) -> Result<(), Halt> {
        if self.grace_until.is_some() {
            return Ok(());
        }
        let (Some(thread), Some(turn)) = (
            self.thread_id.clone(),
            self.stream.turn_id().map(str::to_owned),
        ) else {
            // No turn yet: nothing to interrupt.
            return Err(Halt::Cancelled);
        };
        self.next_id += 1;
        self.wire
            .write(&jsonrpc::request(
                self.next_id,
                "turn/interrupt",
                json!({"threadId": thread, "turnId": turn}),
            ))
            .await?;
        self.grace_until = Some(Instant::now() + self.wire.settings().cancel_grace_d());
        Ok(())
    }

    async fn request(&mut self, id: Value, method: &str, params: &Value) -> Result<(), Halt> {
        if !matches!(
            method,
            "item/commandExecution/requestApproval" | "item/fileChange/requestApproval"
        ) {
            let message = format!("unsupported request: {method}");
            return Ok(self
                .wire
                .write(&jsonrpc::error_response(id, METHOD_NOT_FOUND, &message))
                .await?);
        }
        let req = self.stream.approval(method, params);
        let call_id = req.call_id.clone();
        let decision = if self.wire.cancelled() || self.aborted {
            Decision::Abort
        } else {
            self.stream.approval_requested(req.clone());
            self.flush().await;
            let answer = {
                let check = self.approver.check(&req);
                let cancel = self.wire.cancel_token().clone();
                tokio::select! {
                    biased;
                    () = cancel.cancelled() => None,
                    d = check => Some(d),
                }
            };
            self.wire.touch();
            answer.unwrap_or(Decision::Abort)
        };
        self.stream.approval_resolved(&call_id, &decision);
        self.flush().await;
        if decision == Decision::Abort {
            self.aborted = true;
        }
        self.wire
            .write(&jsonrpc::response(
                id,
                json!({"decision": decision_wire(&decision)}),
            ))
            .await?;
        Ok(())
    }

    async fn flush(&mut self) {
        send(self.events, self.stream.take()).await;
    }
}

fn is_archived(e: &RpcError) -> bool {
    e.message.to_ascii_lowercase().contains("is archived")
}
