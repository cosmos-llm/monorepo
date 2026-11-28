//! open-design's JSONL agent-host profile (`exec --protocol dsh-profile`).
//!
//! open-design drives some harnesses through a small versioned protocol of
//! its own (`packages/dsh-runtime/src/protocol.ts` there). Speaking it lets
//! open-design run a cosmos-llm core as one of its backends. Every line is
//! one JSON object with `v: 1` and a `type`.
//!
//! Host to agent ([`ProfileCommand`]):
//!
//! - `execute {request_id, cwd, prompt, resume_session_id?, model?:
//!   {provider, id}, reasoning_effort?, mcp_servers}` starts the one run
//!   this process serves; a second is refused (`DSH_PROFILE_BUSY`).
//! - `cancel {request_id}` interrupts it. A cancel that arrives before its
//!   `execute` is remembered, and that `execute` ends `cancelled` at once.
//! - `probe` (our addition; open-design runs the binary with `--probe`)
//!   answers with the `probe` identity frame.
//!
//! Agent to host ([`ProfileFrame`]): `ready` first, then for the run
//! `session`, `text`, `thinking`, `tool_call` (arguments as a JSON
//! string), `tool_result`, `usage` (per model turn), and one `result` whose
//! `status` is `completed`, `cancelled` or `failed`. A line that is not a
//! valid command gets `protocol_error`.
//!
//! The host cannot answer questions mid-run, so approvals are denied with
//! [`NON_INTERACTIVE_DENIAL`] (as in `exec`) and `ask_user` questions get
//! `UserAnswer::Unavailable`, so their default applies.
//!
//! [`NON_INTERACTIVE_DENIAL`]: crate::exec::NON_INTERACTIVE_DENIAL

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::time::Duration;

use cosmos_llm_tool::human_input::UserAnswer;
use cosmos_llm_tool::{AgentEvent, Decision, StopReason};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};

use super::{start, stop, CoreFactory, HostRequest, Started};
use crate::error::{CoreError, Result};
use crate::exec::NON_INTERACTIVE_DENIAL;
use crate::protocol::Event;

/// The profile's protocol version (`v` on every line).
pub const PROFILE_VERSION: u32 = 1;

/// The runtime name open-design checks for in identity frames.
pub const OPEN_DESIGN_RUNTIME: &str = "open-design";

/// One profile line: `v` and the message.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ProfileLine<T> {
    /// [`PROFILE_VERSION`].
    pub v: u32,
    /// The message.
    #[serde(flatten)]
    pub body: T,
}

impl<T> ProfileLine<T> {
    /// Wraps `body` at the current version.
    pub fn new(body: T) -> Self {
        Self {
            v: PROFILE_VERSION,
            body,
        }
    }
}

/// The model a host chose.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ModelSelection {
    /// The provider id.
    pub provider: String,
    /// The model id.
    pub id: String,
}

/// Host to agent.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
#[non_exhaustive]
pub enum ProfileCommand {
    /// Run one prompt.
    Execute {
        /// The host's id for this run, echoed on every frame.
        request_id: String,
        /// The workspace.
        cwd: PathBuf,
        /// The prompt.
        prompt: String,
        /// A session to resume.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        resume_session_id: Option<String>,
        /// The model.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<ModelSelection>,
        /// A reasoning effort.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reasoning_effort: Option<String>,
        /// MCP servers, in the host's form.
        #[serde(default)]
        mcp_servers: Vec<Value>,
    },
    /// Stop the run.
    Cancel {
        /// The run.
        request_id: String,
    },
    /// Ask for the `probe` identity frame.
    Probe,
}

/// What the agent can do, in identity frames.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ProfileCapabilities {
    /// `resume_session_id` works.
    pub session_resume: bool,
    /// `cancel` works.
    pub session_cancel: bool,
    /// Text, thinking and tools come as separate frames.
    pub structured_events: bool,
}

impl Default for ProfileCapabilities {
    fn default() -> Self {
        Self {
            session_resume: true,
            session_cancel: true,
            structured_events: true,
        }
    }
}

/// A `result`'s status.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum ResultStatus {
    /// The run finished (or stopped at a limit; see `stop_reason`).
    Completed,
    /// It was cancelled.
    Cancelled,
    /// It failed; see `error`.
    Failed,
}

/// An error on the wire.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct WireError {
    /// A stable code (`DSH_PROFILE_...`).
    pub code: String,
    /// What happened.
    pub message: String,
}

impl WireError {
    /// An error.
    pub fn new(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
        }
    }
}

/// Agent to host.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
#[non_exhaustive]
pub enum ProfileFrame {
    /// The answer to `--probe` or a `probe` command.
    Probe {
        /// The runtime name.
        runtime: String,
        /// [`PROFILE_VERSION`].
        protocol_version: u32,
        /// Our version.
        plugin_version: String,
        /// What works.
        capabilities: ProfileCapabilities,
    },
    /// The first line in stdio mode.
    Ready {
        /// The runtime name.
        runtime: String,
        /// [`PROFILE_VERSION`].
        protocol_version: u32,
        /// Our version.
        plugin_version: String,
        /// What works.
        capabilities: ProfileCapabilities,
    },
    /// The run's session.
    Session {
        /// The run.
        request_id: String,
        /// The session id, to resume later.
        session_id: String,
        /// Whether it continues a stored session.
        resumed: bool,
    },
    /// Assistant text.
    Text {
        /// The run.
        request_id: String,
        /// The text.
        content: String,
    },
    /// Reasoning text.
    Thinking {
        /// The run.
        request_id: String,
        /// The text.
        content: String,
    },
    /// A tool call, ready to run.
    ToolCall {
        /// The run.
        request_id: String,
        /// The call.
        call_id: String,
        /// The tool.
        name: String,
        /// Its arguments, as a JSON string.
        arguments: String,
    },
    /// A tool's result.
    ToolResult {
        /// The run.
        request_id: String,
        /// The call.
        call_id: String,
        /// The tool.
        name: String,
        /// The result as text.
        output: String,
        /// Whether it failed.
        is_error: bool,
    },
    /// Tokens for one model turn.
    Usage {
        /// The run.
        request_id: String,
        /// The provider.
        provider: String,
        /// The model.
        model: String,
        /// Prompt tokens.
        input_tokens: u64,
        /// Completion tokens.
        output_tokens: u64,
        /// Prompt tokens read from cache.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cache_read_tokens: Option<u64>,
        /// Prompt tokens written to cache.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cache_write_tokens: Option<u64>,
    },
    /// The run is over; the last frame for it.
    Result {
        /// The run.
        request_id: String,
        /// How it ended.
        status: ResultStatus,
        /// The session id.
        session_id: String,
        /// The assistant's last text.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        output: Option<String>,
        /// Why the loop stopped (`finished`, `steps`, ...).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        stop_reason: Option<String>,
        /// The requested session could not be resumed.
        resume_rejected: bool,
        /// The failure, when `status` is `failed`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<WireError>,
    },
    /// A line from the host was not a valid command.
    ProtocolError {
        /// The run it concerns, when known.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        request_id: Option<String>,
        /// A stable code.
        code: String,
        /// What was wrong.
        message: String,
    },
}

/// Settings for [`serve_profile`].
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct ProfileOptions {
    /// The runtime name in identity frames; open-design accepts only
    /// [`OPEN_DESIGN_RUNTIME`].
    pub runtime: String,
    /// `plugin_version`.
    pub plugin_version: String,
    /// What the identity frames claim.
    pub capabilities: ProfileCapabilities,
    /// The provider named in `usage` frames when `execute` names none.
    pub default_provider: String,
    /// How long a core may take to say it is configured.
    pub ready_timeout: Duration,
}

impl Default for ProfileOptions {
    fn default() -> Self {
        Self {
            runtime: OPEN_DESIGN_RUNTIME.to_owned(),
            plugin_version: env!("CARGO_PKG_VERSION").to_owned(),
            capabilities: ProfileCapabilities::default(),
            default_provider: String::new(),
            ready_timeout: Duration::from_secs(30),
        }
    }
}

impl ProfileOptions {
    /// The `probe` identity frame.
    pub fn probe_frame(&self) -> ProfileFrame {
        ProfileFrame::Probe {
            runtime: self.runtime.clone(),
            protocol_version: PROFILE_VERSION,
            plugin_version: self.plugin_version.clone(),
            capabilities: self.capabilities,
        }
    }

    fn ready_frame(&self) -> ProfileFrame {
        ProfileFrame::Ready {
            runtime: self.runtime.clone(),
            protocol_version: PROFILE_VERSION,
            plugin_version: self.plugin_version.clone(),
            capabilities: self.capabilities,
        }
    }
}

/// One line for `frame`.
///
/// ```
/// use cosmos_llm_agent_core::host::profile::{frame_line, ProfileOptions};
///
/// let line = frame_line(&ProfileOptions::default().probe_frame()).unwrap();
/// assert!(line.starts_with(r#"{"v":1,"type":"probe","runtime":"open-design""#));
/// ```
///
/// # Errors
///
/// Only if the frame cannot be serialized.
pub fn frame_line(frame: &ProfileFrame) -> Result<String> {
    Ok(serde_json::to_string(&ProfileLine::new(frame))?)
}

struct Run {
    request_id: String,
    started: Started,
    provider: String,
    tools: HashMap<String, String>,
    turn_text: String,
    last_error: Option<String>,
    cancelled: bool,
}

/// Serves the profile on `input`/`output`: one run, then returns. See the
/// [module docs](self).
///
/// # Errors
///
/// When writing `output` fails.
pub async fn serve_profile<R, W>(
    factory: &dyn CoreFactory,
    input: R,
    mut output: W,
    opts: &ProfileOptions,
) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    write(&mut output, &opts.ready_frame()).await?;
    let mut lines = BufReader::new(input).lines();
    let mut early_cancels: HashSet<String> = HashSet::new();
    let mut run: Option<Run> = None;
    let mut input_open = true;
    let mut done = false;
    while !done {
        if let Some(ev) = run.as_mut().and_then(|r| r.started.backlog.pop_front()) {
            done = on_event(&mut output, run.as_mut(), ev).await?;
            continue;
        }
        if !input_open && run.is_none() {
            break;
        }
        tokio::select! {
            line = lines.next_line(), if input_open => {
                let line = match line {
                    Ok(Some(l)) => l,
                    Ok(None) | Err(_) => {
                        input_open = false;
                        continue;
                    }
                };
                if line.trim().is_empty() {
                    continue;
                }
                let current = run.as_ref().map(|r| r.request_id.clone());
                let cmd = match serde_json::from_str::<ProfileLine<ProfileCommand>>(&line) {
                    Ok(c) if c.v == PROFILE_VERSION => c.body,
                    _ => {
                        let frame = ProfileFrame::ProtocolError {
                            request_id: current,
                            code: "DSH_PROFILE_INVALID_COMMAND".into(),
                            message: "the host sent an invalid profile command".into(),
                        };
                        write(&mut output, &frame).await?;
                        continue;
                    }
                };
                match cmd {
                    ProfileCommand::Probe => write(&mut output, &opts.probe_frame()).await?,
                    ProfileCommand::Cancel { request_id } => match run.as_mut() {
                        Some(r) if r.request_id == request_id => {
                            if !r.cancelled {
                                r.cancelled = true;
                                let _ = r.started.handle.interrupt().await;
                            }
                        }
                        _ => {
                            early_cancels.insert(request_id);
                        }
                    },
                    ProfileCommand::Execute { request_id, .. } if run.is_some() => {
                        let frame = ProfileFrame::ProtocolError {
                            request_id: Some(request_id),
                            code: "DSH_PROFILE_BUSY".into(),
                            message: "this profile process accepts exactly one execute command".into(),
                        };
                        write(&mut output, &frame).await?;
                    }
                    ProfileCommand::Execute {
                        request_id,
                        cwd,
                        prompt,
                        resume_session_id,
                        model,
                        reasoning_effort,
                        mcp_servers,
                    } => {
                        let resuming = resume_session_id.is_some();
                        if early_cancels.remove(&request_id) {
                            let frame = ProfileFrame::Result {
                                request_id,
                                status: ResultStatus::Cancelled,
                                session_id: resume_session_id.unwrap_or_default(),
                                output: None,
                                stop_reason: None,
                                resume_rejected: false,
                                error: None,
                            };
                            write(&mut output, &frame).await?;
                            break;
                        }
                        let mut req = HostRequest::new(cwd);
                        req.resume = resume_session_id.clone();
                        req.model = model.as_ref().map(|m| m.id.clone());
                        req.provider = model.as_ref().map(|m| m.provider.clone());
                        req.reasoning_effort = reasoning_effort;
                        req.mcp_servers = mcp_servers;
                        let started = match start(factory, &req, opts.ready_timeout).await {
                            Ok(s) => s,
                            Err(e) => {
                                let code = if resuming {
                                    "DSH_PROFILE_RESUME_REJECTED"
                                } else {
                                    "DSH_PROFILE_SESSION_CREATE_FAILED"
                                };
                                let frame = ProfileFrame::Result {
                                    request_id,
                                    status: ResultStatus::Failed,
                                    session_id: resume_session_id.unwrap_or_default(),
                                    output: None,
                                    stop_reason: None,
                                    resume_rejected: resuming,
                                    error: Some(WireError::new(code, e.to_string())),
                                };
                                write(&mut output, &frame).await?;
                                break;
                            }
                        };
                        let frame = ProfileFrame::Session {
                            request_id: request_id.clone(),
                            session_id: started.session_id.clone(),
                            resumed: resuming,
                        };
                        write(&mut output, &frame).await?;
                        if started.handle.user_text(prompt).await.is_err() {
                            return Err(CoreError::Setup("the core stopped before the prompt".into()));
                        }
                        let provider = model
                            .map(|m| m.provider)
                            .unwrap_or_else(|| opts.default_provider.clone());
                        run = Some(Run {
                            request_id,
                            started,
                            provider,
                            tools: HashMap::new(),
                            turn_text: String::new(),
                            last_error: None,
                            cancelled: false,
                        });
                    }
                }
            }
            ev = next(&mut run) => {
                done = match ev {
                    Some(ev) => on_event(&mut output, run.as_mut(), ev).await?,
                    None => {
                        let r = run.as_ref();
                        let frame = ProfileFrame::Result {
                            request_id: r.map(|r| r.request_id.clone()).unwrap_or_default(),
                            status: ResultStatus::Failed,
                            session_id: r.map(|r| r.started.session_id.clone()).unwrap_or_default(),
                            output: None,
                            stop_reason: None,
                            resume_rejected: false,
                            error: Some(WireError::new("DSH_PROFILE_EXECUTION_FAILED", "the core stopped unexpectedly")),
                        };
                        write(&mut output, &frame).await?;
                        run = None;
                        true
                    }
                };
            }
        }
    }
    if let Some(mut r) = run {
        stop(&r.started.handle, &mut r.started.events).await;
    }
    Ok(())
}

async fn next(run: &mut Option<Run>) -> Option<Event> {
    match run {
        Some(r) => r.started.events.recv().await,
        None => std::future::pending().await,
    }
}

async fn write<W: AsyncWrite + Unpin>(out: &mut W, frame: &ProfileFrame) -> Result<()> {
    let mut line = frame_line(frame)?.into_bytes();
    line.push(b'\n');
    out.write_all(&line)
        .await
        .map_err(|e| CoreError::io("profile output", e))?;
    out.flush()
        .await
        .map_err(|e| CoreError::io("profile output", e))
}

fn snake(reason: StopReason) -> String {
    // `StopReason` is tagged (`{"type": "finished"}`); the wire wants the tag.
    serde_json::to_value(reason)
        .ok()
        .and_then(|v| {
            v.get("type")
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned)
        })
        .unwrap_or_else(|| "unknown".into())
}

/// Handles one core event; true once the run's `result` is written.
async fn on_event<W: AsyncWrite + Unpin>(
    out: &mut W,
    run: Option<&mut Run>,
    ev: Event,
) -> Result<bool> {
    let Some(r) = run else { return Ok(false) };
    let rid = r.request_id.clone();
    let frame = match ev {
        Event::Agent(AgentEvent::TurnStarted { .. }) => {
            r.turn_text.clear();
            None
        }
        Event::Agent(AgentEvent::TextDelta { text }) if !text.is_empty() => {
            r.turn_text.push_str(&text);
            Some(ProfileFrame::Text {
                request_id: rid,
                content: text,
            })
        }
        Event::Agent(AgentEvent::ThinkingDelta { text }) if !text.is_empty() => {
            Some(ProfileFrame::Thinking {
                request_id: rid,
                content: text,
            })
        }
        Event::Agent(AgentEvent::ToolCallReady {
            call_id,
            name,
            input,
            ..
        }) => {
            r.tools.insert(call_id.clone(), name.clone());
            Some(ProfileFrame::ToolCall {
                request_id: rid,
                call_id,
                name,
                arguments: input.to_string(),
            })
        }
        Event::Agent(AgentEvent::ToolFinished { call_id, result }) => {
            let name = r
                .tools
                .get(&call_id)
                .cloned()
                .unwrap_or_else(|| "tool".into());
            Some(ProfileFrame::ToolResult {
                request_id: rid,
                call_id,
                name,
                output: result.as_text(),
                is_error: result.is_error,
            })
        }
        Event::Agent(AgentEvent::Usage { turn, .. }) => Some(ProfileFrame::Usage {
            request_id: rid,
            provider: r.provider.clone(),
            model: r.started.model.clone(),
            input_tokens: turn.prompt_tokens,
            output_tokens: turn.completion_tokens,
            cache_read_tokens: (turn.cache_read_tokens > 0).then_some(turn.cache_read_tokens),
            cache_write_tokens: (turn.cache_write_tokens > 0).then_some(turn.cache_write_tokens),
        }),
        Event::Agent(AgentEvent::InputRequested { request }) => {
            let _ = r
                .started
                .handle
                .respond_input(request.id, UserAnswer::Unavailable)
                .await;
            None
        }
        Event::Subagent { inner, .. } => {
            if let AgentEvent::InputRequested { request } = *inner {
                let _ = r
                    .started
                    .handle
                    .respond_input(request.id, UserAnswer::Unavailable)
                    .await;
            }
            None
        }
        Event::ApprovalRequested { call_id, .. } => {
            let _ = r
                .started
                .handle
                .approve(call_id, Decision::deny(NON_INTERACTIVE_DENIAL))
                .await;
            None
        }
        Event::Error { message, .. } => {
            // Kept for the result; the run's end says whether it failed.
            r.last_error = Some(message);
            None
        }
        Event::RunFinished { reason, .. } => {
            let last_error = r.last_error.take();
            let (status, error) = match reason {
                Some(
                    StopReason::Finished
                    | StopReason::Steps
                    | StopReason::Budget
                    | StopReason::TimedOut,
                ) => (ResultStatus::Completed, None),
                Some(StopReason::Interrupted | StopReason::Aborted) => {
                    (ResultStatus::Cancelled, None)
                }
                _ => (
                    ResultStatus::Failed,
                    Some(WireError::new(
                        "DSH_PROFILE_TURN_FAILED",
                        last_error.unwrap_or_else(|| "the run failed".into()),
                    )),
                ),
            };
            let status = if r.cancelled && status != ResultStatus::Failed {
                ResultStatus::Cancelled
            } else {
                status
            };
            let text = std::mem::take(&mut r.turn_text);
            let frame = ProfileFrame::Result {
                request_id: rid,
                status,
                session_id: r.started.session_id.clone(),
                output: (!text.is_empty()).then_some(text),
                stop_reason: reason.map(snake),
                resume_rejected: false,
                error,
            };
            write(out, &frame).await?;
            return Ok(true);
        }
        _ => None,
    };
    if let Some(f) = frame {
        write(out, &f).await?;
    }
    Ok(false)
}
