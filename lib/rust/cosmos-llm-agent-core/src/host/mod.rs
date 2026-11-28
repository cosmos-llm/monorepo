//! Being driven: other hosts' agent protocols lowered onto our [`Op`]s and
//! [`Event`]s (`../TODO/-1133`).
//!
//! `cosmos-llm-backend` drives foreign agents. This module is the reverse,
//! so an editor or an agent host can drive a cosmos-llm core as one of its
//! backends:
//!
//! - [`acp::serve_acp`]: the core as an Agent Client Protocol agent, which
//!   is what editors speak. Prompts become `Op::UserInput`, our events
//!   become `session/update`s, and approval questions (and `ask_user`
//!   choices and confirmations) become `session/request_permission`s
//!   answered by the editor.
//! - [`profile::serve_profile`]: open-design's versioned JSONL agent-host
//!   profile (`execute`, `cancel`, then `text`, `tool_call`, ..., `result`).
//!
//! Neither changes the core: each reads and writes lines on a pair of
//! streams and talks to cores through [`CoreHandle`] and their event
//! receiver. Cores are started through a [`CoreFactory`], from a
//! [`HostRequest`] that says what the host asked for. `exec --protocol acp`
//! and `exec --protocol dsh-profile` ([`crate::cli`]) wire them to stdio.

pub mod acp;
pub mod profile;

use std::collections::VecDeque;
use std::path::PathBuf;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::mpsc::Receiver;

use crate::core::CoreHandle;
use crate::error::{CoreError, Result};
use crate::policy::ApprovalMode;
use crate::protocol::{Event, Op};

/// A protocol [`exec`](crate::exec) can serve on stdio instead of running
/// one prompt.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum HostProtocol {
    /// The Agent Client Protocol ([`acp`]).
    Acp,
    /// open-design's JSONL profile ([`profile`]).
    DshProfile,
}

impl std::str::FromStr for HostProtocol {
    type Err = String;
    fn from_str(s: &str) -> std::result::Result<Self, String> {
        match s {
            "acp" => Ok(Self::Acp),
            "dsh-profile" | "dsh_profile" => Ok(Self::DshProfile),
            other => Err(format!("unknown protocol '{other}' (acp, dsh-profile)")),
        }
    }
}

/// What a host asked for when it opened a session: the input to a
/// [`CoreFactory`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct HostRequest {
    /// The workspace.
    pub cwd: PathBuf,
    /// A stored session to resume (its id).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume: Option<String>,
    /// The model id, when the host chose one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// The provider, when the host chose one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    /// A reasoning effort (`low`, `medium`, `high`, ...).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_effort: Option<String>,
    /// MCP servers the host offered, in its wire form. The core does not
    /// connect to them; a factory may.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp_servers: Vec<Value>,
}

impl HostRequest {
    /// A request for a new session in `cwd`.
    pub fn new(cwd: impl Into<PathBuf>) -> Self {
        Self {
            cwd: cwd.into(),
            resume: None,
            model: None,
            provider: None,
            reasoning_effort: None,
            mcp_servers: Vec::new(),
        }
    }

    /// Resumes the stored session `id`.
    #[must_use]
    pub fn resume(mut self, id: impl Into<String>) -> Self {
        self.resume = Some(id.into());
        self
    }

    /// Sets the model.
    #[must_use]
    pub fn model(mut self, model: impl Into<String>) -> Self {
        self.model = Some(model.into());
        self
    }
}

/// Starts a core for a host's session.
///
/// Implemented for any `Fn(&HostRequest) -> Result<(CoreHandle,
/// Receiver<Event>)>`, such as a closure around
/// [`CoreBuilder::start`](crate::CoreBuilder::start).
pub trait CoreFactory: Send + Sync {
    /// Builds and starts a core.
    ///
    /// # Errors
    ///
    /// Whatever stops the core from starting; a resume of an unknown
    /// session should be [`CoreError::NoSuchSession`].
    fn start(&self, request: &HostRequest) -> Result<(CoreHandle, Receiver<Event>)>;
}

impl<F> CoreFactory for F
where
    F: Fn(&HostRequest) -> Result<(CoreHandle, Receiver<Event>)> + Send + Sync,
{
    fn start(&self, request: &HostRequest) -> Result<(CoreHandle, Receiver<Event>)> {
        self(request)
    }
}

/// A started core, with the events read ahead while waiting for it.
pub(crate) struct Started {
    pub(crate) handle: CoreHandle,
    pub(crate) events: Receiver<Event>,
    pub(crate) backlog: VecDeque<Event>,
    pub(crate) session_id: String,
    pub(crate) model: String,
    pub(crate) mode: ApprovalMode,
    /// The resumed transcript, when the core sent one.
    pub(crate) history: Option<Vec<crate::record::DisplayItem>>,
}

/// Starts a core and waits for its `SessionConfigured` (and, when
/// resuming, its `HistoryLoaded`).
pub(crate) async fn start(
    factory: &dyn CoreFactory,
    request: &HostRequest,
    ready_timeout: Duration,
) -> Result<Started> {
    let (handle, mut events) = factory.start(request)?;
    let mut backlog = VecDeque::new();
    let wait = async {
        loop {
            match events.recv().await {
                Some(Event::SessionConfigured {
                    session_id,
                    model,
                    mode,
                    ..
                }) => return Ok((session_id, model, mode)),
                Some(Event::Error {
                    message,
                    fatal: true,
                }) => return Err(CoreError::Setup(message)),
                Some(other) => backlog.push_back(other),
                None => {
                    return Err(CoreError::Setup(
                        "the core stopped before it was ready".into(),
                    ))
                }
            }
        }
    };
    let (session_id, model, mode) = tokio::time::timeout(ready_timeout, wait)
        .await
        .map_err(|_| CoreError::Setup("the core did not become ready in time".into()))??;
    let mut history = None;
    if request.resume.is_some() {
        // A resumed core sends its transcript right after it is configured.
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(500), events.recv()).await
        {
            match ev {
                Event::HistoryLoaded { items } => history = Some(items),
                other => backlog.push_back(other),
            }
        }
    }
    Ok(Started {
        handle,
        events,
        backlog,
        session_id,
        model,
        mode,
        history,
    })
}

/// Asks a core to stop and waits (a little) for it to flush its session.
pub(crate) async fn stop(handle: &CoreHandle, events: &mut Receiver<Event>) {
    if handle.send(Op::Shutdown).await.is_ok() {
        let drain = async {
            while let Some(ev) = events.recv().await {
                if matches!(ev, Event::ShutdownComplete) {
                    break;
                }
            }
        };
        let _ = tokio::time::timeout(Duration::from_secs(10), drain).await;
    }
}
