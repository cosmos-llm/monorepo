//! Running a turn on a backend and streaming our events.

use std::sync::Arc;

use cosmos_llm::CancellationToken;
use cosmos_llm_tool::human_input::HumanInputGate;
use cosmos_llm_tool::{AgentEvent, Approver};
use tokio::sync::mpsc;

use crate::detect::Detected;
use crate::framer::{Frame, JsonLines};
use crate::launch::stream_json_user_message;
use crate::launch::{plan, Invocation, LaunchError, PlanOptions, Turn};
use crate::normalize::{for_format, NormalizeOptions, Normalizer, Unsupported};
use crate::process::{spawn, ExitInfo, SpawnError};
use crate::spec::{BackendSpec, StreamFormat};
use crate::steer::{next_message, SteerHandle, Steering};
use crate::tool_names::ToolNameMap;

/// Settings for [`run`].
#[derive(Clone, Default)]
#[non_exhaustive]
pub struct RunOptions {
    /// Where prompt files go, for specs that deliver by file.
    pub plan: PlanOptions,
    /// How tool names are mapped. Defaults to the built-in map.
    pub tool_names: Option<ToolNameMap>,
    /// Send frames no other event carries as `AgentEvent::Raw`.
    pub emit_raw: bool,
    /// Stops the run: the process is killed and the open turn ends with
    /// `TurnStop::Interrupted`.
    pub cancel: Option<CancellationToken>,
    /// Takes more user messages while the turn runs (`-1131`). The turn
    /// keeps the backend's input channel open, when its spec has one.
    pub steer: Option<SteerHandle>,
    /// Answers a protocol backend's approval requests (ACP's
    /// `session/request_permission`, the Codex app-server's
    /// `requestApproval`s). Without one, `Posture::Unattended` allows and
    /// `Posture::Supervised` denies.
    pub approver: Option<Arc<dyn Approver>>,
    /// Answers a protocol backend's questions for a person (pi's
    /// `extension_ui_request` dialogs). Without one, each question gets
    /// its default (confirm: yes, select: the first option) or is
    /// cancelled.
    pub input: Option<Arc<HumanInputGate>>,
    /// Watchdog, timeouts and process lifetime for the Codex app-server and
    /// pi drivers.
    pub driver: crate::driver::DriverSettings,
    /// Watchdog and timeouts for ACP runs.
    #[cfg(feature = "acp")]
    pub acp: crate::acp::AcpSettings,
}

impl std::fmt::Debug for RunOptions {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut d = f.debug_struct("RunOptions");
        d.field("plan", &self.plan)
            .field("tool_names", &self.tool_names)
            .field("emit_raw", &self.emit_raw)
            .field("cancel", &self.cancel)
            .field("steer", &self.steer.as_ref().map(SteerHandle::check))
            .field("approver", &self.approver.as_ref().map(|_| "<approver>"))
            .field("input", &self.input)
            .field("driver", &self.driver);
        #[cfg(feature = "acp")]
        d.field("acp", &self.acp);
        d.finish()
    }
}

impl RunOptions {
    /// Sets the cancellation token.
    #[must_use]
    pub fn cancel(mut self, token: CancellationToken) -> Self {
        self.cancel = Some(token);
        self
    }

    /// Sends unrecognized frames as `Raw` events.
    #[must_use]
    pub fn emit_raw(mut self, on: bool) -> Self {
        self.emit_raw = on;
        self
    }

    /// Sets the steering handle.
    #[must_use]
    pub fn steer(mut self, handle: SteerHandle) -> Self {
        self.steer = Some(handle);
        self
    }

    /// Sets the tool-name map.
    #[must_use]
    pub fn tool_names(mut self, map: ToolNameMap) -> Self {
        self.tool_names = Some(map);
        self
    }

    /// Sets the approver for a protocol backend's approval requests.
    #[must_use]
    pub fn approver(mut self, approver: Arc<dyn Approver>) -> Self {
        self.approver = Some(approver);
        self
    }

    /// Sets the gate a protocol backend's questions go through.
    #[must_use]
    pub fn input(mut self, gate: Arc<HumanInputGate>) -> Self {
        self.input = Some(gate);
        self
    }

    /// Sets the protocol drivers' limits.
    #[must_use]
    pub fn driver(mut self, settings: crate::driver::DriverSettings) -> Self {
        self.driver = settings;
        self
    }

    /// Sets the ACP watchdog and timeouts.
    #[cfg(feature = "acp")]
    #[must_use]
    pub fn acp(mut self, settings: crate::acp::AcpSettings) -> Self {
        self.acp = settings;
        self
    }

    /// Sets the planning options.
    #[must_use]
    pub fn plan(mut self, plan: PlanOptions) -> Self {
        self.plan = plan;
        self
    }
}

/// How a run went.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct RunOutcome {
    /// How the process exited.
    pub exit: ExitInfo,
    /// The backend's own session id, to continue it next turn.
    pub session_id: Option<String>,
    /// The backend reported the end of its turn (or, for plain text, exited
    /// cleanly).
    pub completed: bool,
    /// The run failed; an `Error` event was sent.
    pub failed: bool,
    /// The cancellation token fired.
    pub interrupted: bool,
    /// Whether the stored session the turn asked to resume was continued.
    /// `None` when the turn did not resume, or the backend gives no signal
    /// (the CLI formats). An ACP agent that cannot load sessions gets a new
    /// one and `Some(false)`.
    pub resumed: Option<bool>,
    /// The turn tried to resume and the backend's structured signal says
    /// the stored session was rejected (see
    /// [`ResumeFailure`](crate::resume::ResumeFailure)). Always false for a
    /// turn that did not resume.
    pub resume_rejected: bool,
    /// Each ACP permission request and its answer, in order.
    #[cfg(feature = "acp")]
    pub approvals: Vec<crate::acp::PermissionRecord>,
}

/// Why a run could not start.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum BackendError {
    /// See [`LaunchError`].
    #[error(transparent)]
    Launch(#[from] LaunchError),
    /// See [`SpawnError`].
    #[error(transparent)]
    Spawn(#[from] SpawnError),
    /// See [`Unsupported`].
    #[error(transparent)]
    Unsupported(#[from] Unsupported),
    /// Reading the process failed.
    #[error("reading the backend failed: {0}")]
    Io(#[from] std::io::Error),
    /// The invocation does not fit the backend's protocol.
    #[error("{0}")]
    Protocol(String),
}

/// Plans, spawns and normalizes one turn, sending events on `events` as
/// they happen. A dropped receiver is ignored.
///
/// A process that exits non-zero, or ends without saying its turn is over,
/// gets an `Error` event with the tail of its stderr, unless the stream
/// already carried one.
///
/// # Errors
///
/// When the turn cannot be planned or started. Once the process runs,
/// failures are reported as events and in [`RunOutcome`].
pub async fn run(
    spec: &BackendSpec,
    detected: &Detected,
    turn: &Turn,
    options: RunOptions,
    events: mpsc::Sender<AgentEvent>,
) -> Result<RunOutcome, BackendError> {
    let inv = plan(spec, detected, &steered(turn, &options), &options.plan)?;
    run_invocation(&inv, spec.stream_format, options, events).await
}

/// The turn, asking for an input channel when a steering handle is given.
pub(crate) fn steered(turn: &Turn, options: &RunOptions) -> Turn {
    let mut t = turn.clone();
    t.steer |= options.steer.is_some();
    t
}

/// Marks the steering handle's run over however the run ends.
pub(crate) struct SteerDone(pub(crate) Option<SteerHandle>);

impl Drop for SteerDone {
    fn drop(&mut self) {
        if let Some(h) = &self.0 {
            h.finish();
        }
    }
}

enum Wake {
    Read(usize),
    Cancel,
    Steer(Option<String>),
}

/// Like [`run`], for an [`Invocation`] already planned.
///
/// # Errors
///
/// As for [`run`].
pub async fn run_invocation(
    inv: &Invocation,
    format: StreamFormat,
    options: RunOptions,
    events: mpsc::Sender<AgentEvent>,
) -> Result<RunOutcome, BackendError> {
    let _done = SteerDone(options.steer.clone());
    #[cfg(feature = "acp")]
    if format == StreamFormat::AcpJsonRpc {
        return crate::acp::run(inv, options, events).await;
    }
    if format == StreamFormat::CodexAppServer {
        return crate::codex_app::run(inv, options, events).await;
    }
    if format == StreamFormat::PiRpc {
        return crate::pi_rpc::run(inv, options, events).await;
    }
    let norm_opts = NormalizeOptions::new(inv.backend.clone())
        .tool_names(options.tool_names.unwrap_or_default())
        .emit_raw(options.emit_raw);
    let mut normalizer = for_format(format, norm_opts)?;
    let mut process = spawn(inv).await?;
    let mut reader = Reader::new(format);
    let cancel = options.cancel.unwrap_or_default();
    let mut buf = vec![0u8; 16 * 1024];
    let mut interrupted = false;
    let mut steer = match &options.steer {
        Some(h) if inv.steering == Steering::StdinJsonl && process.stdin_open() => Some(h.open()),
        Some(h) => {
            h.unsupported();
            None
        }
        None => None,
    };

    loop {
        let woke = tokio::select! {
            r = process.read(&mut buf) => Wake::Read(r?),
            () = cancel.cancelled() => Wake::Cancel,
            m = next_message(&mut steer) => Wake::Steer(m),
        };
        match woke {
            Wake::Cancel => {
                interrupted = true;
                break;
            }
            Wake::Read(0) => break,
            Wake::Read(n) => {
                for frame in reader.push(&buf[..n]) {
                    send(&events, normalizer.feed(frame)).await;
                }
            }
            Wake::Steer(Some(text)) => {
                if process.write_line(stream_json_user_message(&text)) {
                    send(&events, vec![AgentEvent::InputDelivered { text }]).await;
                }
            }
            Wake::Steer(None) => steer = None,
        }
        // The turn is over: close stdin so the CLI can exit. Never on a
        // `tool_use` stop, which is not the end of the backend's turn.
        if normalizer.ended() && process.stdin_open() {
            process.close_stdin();
            if let Some(h) = &options.steer {
                h.close();
            }
            steer = None;
        }
    }

    if interrupted {
        process.kill().await;
        send(&events, normalizer.interrupt()).await;
    } else {
        for frame in reader.finish() {
            send(&events, normalizer.feed(frame)).await;
        }
    }
    let exit = process.wait().await?;
    let completed = normalizer.ended() || (format == StreamFormat::Plain && exit.success());

    let mut failed = normalizer.errored();
    if !interrupted && !failed && (!exit.success() || !completed) {
        failed = true;
        send(&events, vec![exit_error(&inv.backend, &exit, completed)]).await;
    }
    if !interrupted && !failed {
        send(&events, normalizer.finish()).await;
    }
    Ok(RunOutcome {
        exit,
        session_id: normalizer.session_id().map(str::to_owned),
        completed,
        failed,
        interrupted,
        resumed: None,
        resume_rejected: inv.resuming && normalizer.resume_rejected(),
        #[cfg(feature = "acp")]
        approvals: Vec::new(),
    })
}

fn exit_error(backend: &str, exit: &ExitInfo, completed: bool) -> AgentEvent {
    let how = match exit.code {
        Some(0) if !completed => "exited before finishing its turn".to_owned(),
        Some(c) => format!("exited with code {c}"),
        None => "was killed by a signal".to_owned(),
    };
    let tail = exit.stderr_tail.trim();
    let message = if tail.is_empty() {
        format!("{backend} {how}")
    } else {
        format!("{backend} {how}: {tail}")
    };
    AgentEvent::Error {
        message,
        retryable: false,
    }
}

async fn send(tx: &mpsc::Sender<AgentEvent>, events: Vec<AgentEvent>) {
    for e in events {
        let _ = tx.send(e).await;
    }
}

/// Frames for JSON formats; whole untrimmed lines for plain text.
enum Reader {
    Json(JsonLines),
    Plain(Vec<u8>),
}

impl Reader {
    fn new(format: StreamFormat) -> Self {
        if format == StreamFormat::Plain {
            Self::Plain(Vec::new())
        } else {
            Self::Json(JsonLines::new())
        }
    }

    fn push(&mut self, bytes: &[u8]) -> Vec<Frame> {
        match self {
            Self::Json(j) => j.push(bytes),
            Self::Plain(partial) => {
                partial.extend_from_slice(bytes);
                let mut out = Vec::new();
                while let Some(pos) = partial.iter().position(|b| *b == b'\n') {
                    let line: Vec<u8> = partial.drain(..=pos).collect();
                    out.push(Frame::Text(String::from_utf8_lossy(&line).into_owned()));
                }
                out
            }
        }
    }

    fn finish(&mut self) -> Vec<Frame> {
        match self {
            Self::Json(j) => j.finish(),
            Self::Plain(partial) if !partial.is_empty() => {
                vec![Frame::Text(
                    String::from_utf8_lossy(&std::mem::take(partial)).into_owned(),
                )]
            }
            Self::Plain(_) => Vec::new(),
        }
    }
}

/// Feeds a whole recorded stream through a normalizer, as [`run`] would.
/// For fixtures and tests.
///
/// # Errors
///
/// [`Unsupported`] for a format with no normalizer.
pub fn normalize_all(
    format: StreamFormat,
    options: NormalizeOptions,
    stdout: &[u8],
) -> Result<Vec<AgentEvent>, Unsupported> {
    let mut n: Box<dyn Normalizer> = for_format(format, options)?;
    let mut reader = Reader::new(format);
    let mut out = Vec::new();
    for frame in reader.push(stdout).into_iter().chain(reader.finish()) {
        out.extend(n.feed(frame));
    }
    if !n.errored() {
        out.extend(n.finish());
    }
    Ok(out)
}
