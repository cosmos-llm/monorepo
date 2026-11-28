//! An Agent Client Protocol client: drive any ACP agent over stdio.
//!
//! ACP is JSON-RPC 2.0, one message per line, over the agent's stdin and
//! stdout. One client covers every ACP agent; a spec only says how to start
//! it:
//!
//! ```json
//! {"id": "my-acp-agent", "bins": ["my-agent"],
//!  "args": [{"args": ["--acp"]}],
//!  "prompt_delivery": {"methods": ["protocol"]},
//!  "stream_format": "acp_json_rpc", "approvals": "routed"}
//! ```
//!
//! [`crate::run()`] then does, for that spec:
//!
//! 1. `initialize`, declaring no file-system or terminal capabilities, so
//!    the agent uses its own tools.
//! 2. `session/load` when the turn resumes a session and the agent can load
//!    one (the history it replays is not re-sent as events), otherwise, or
//!    when the load returns an error, `session/new`.
//!    [`RunOutcome::resumed`](crate::RunOutcome::resumed) says which. A new
//!    session in place of a stored one gets
//!    [`ProtocolTurn::fallback_prompt`](crate::ProtocolTurn::fallback_prompt)
//!    when there is one (the full transcript, from
//!    [`run_resumable`](crate::run_resumable)), after an
//!    `AgentEvent::SessionReseeded`.
//! 3. With a model: `session/set_config_option`, falling back to
//!    `session/set_model`. If neither works the run fails rather than using
//!    another model.
//! 4. `session/prompt` with a text block and a `resource_link` per image.
//!    Its `session/update` notifications become `AgentEvent`s (see
//!    [`crate::normalize`]).
//! 5. On cancellation, `session/cancel`, then the process is killed if the
//!    prompt has not returned within [`AcpSettings::cancel_grace_ms`].
//!
//! ## Permissions
//!
//! A `session/request_permission` goes to the [`Approver`] in
//! [`RunOptions::approver`](crate::RunOptions::approver) as an
//! `ApprovalRequest` with [`ToolOrigin::Backend`], with
//! `ApprovalRequested`/`ApprovalResolved` events around it, exactly as our
//! own loop asks. The [`Decision`] goes back as one of the agent's options
//! ([`choose_option`]); an `AllowAlways` is also remembered, so later
//! calls it covers are answered without asking. With no approver,
//! [`Posture::Unattended`] uses [`UnattendedApprover`] and
//! [`Posture::Supervised`] denies. If no offered option fits the decision,
//! the turn is cancelled and the run fails instead of hanging. Every answer
//! is in [`RunOutcome::approvals`](crate::RunOutcome::approvals).
//!
//! The approver may take as long as it likes: the silence watchdog does not
//! count time spent waiting on it.
//!
//! ## Tool rows
//!
//! Every call that was shown gets a `ToolFinished`. One the agent never
//! closes is closed when the turn ends (or is interrupted) with an error
//! outcome whose `display` is `{"host_synthesized": true, "reason": ...}`.
//!
//! ## Watchdog and timeouts
//!
//! [`AcpSettings::silence_limit_ms`] (10 minutes by default) fails the run
//! when the agent prints nothing for that long; every line resets it, and 0
//! disables it. Requests other than `session/prompt` also time out after
//! [`AcpSettings::request_timeout_ms`]. Both failures are retryable, and an
//! error the agent reports is marked retryable when the provider-error
//! pattern table ([`cosmos_llm::failure`]) says it is transient
//! (`overloaded`, `stream idle timeout`, ...).
//!
//! [`Approver`]: cosmos_llm_tool::Approver
//! [`ToolOrigin::Backend`]: cosmos_llm_tool::ToolOrigin::Backend
//! [`Decision`]: cosmos_llm_tool::Decision
//! [`Posture::Unattended`]: crate::Posture::Unattended
//! [`Posture::Supervised`]: crate::Posture::Supervised

mod client;
mod permission;
pub mod server;

use std::time::Duration;

use serde::{Deserialize, Serialize};

pub(crate) use client::run;
pub use permission::{
    choose_option, PermissionOption, PermissionOptionKind, PermissionOutcome, PermissionRecord,
    UnattendedApprover, SESSION_OPTION_ID,
};

/// The ACP protocol version this client speaks.
pub const PROTOCOL_VERSION: u32 = 1;

/// Limits for an ACP run.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::acp::AcpSettings;
/// use std::time::Duration;
///
/// let s = AcpSettings::default().silence_limit(Duration::from_secs(30));
/// assert_eq!(s.silence_limit_ms, 30_000);
/// assert_eq!(AcpSettings::default().silence_limit_ms, 600_000);
/// ```
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct AcpSettings {
    /// Fail when the agent prints nothing for this long, in milliseconds.
    /// Every line resets it; time spent waiting on our approver does not
    /// count. 0 disables it.
    #[serde(default = "default_silence")]
    pub silence_limit_ms: u64,
    /// How long a request other than `session/prompt` may take, in
    /// milliseconds. 0 disables it.
    #[serde(default = "default_request")]
    pub request_timeout_ms: u64,
    /// After `session/cancel`, and after closing stdin at the end, how long
    /// the agent has before it is killed, in milliseconds.
    #[serde(default = "default_grace")]
    pub cancel_grace_ms: u64,
}

fn default_silence() -> u64 {
    600_000
}

fn default_request() -> u64 {
    120_000
}

fn default_grace() -> u64 {
    5_000
}

impl Default for AcpSettings {
    fn default() -> Self {
        Self {
            silence_limit_ms: default_silence(),
            request_timeout_ms: default_request(),
            cancel_grace_ms: default_grace(),
        }
    }
}

fn millis(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}

impl AcpSettings {
    /// Sets the silence limit; zero disables it.
    #[must_use]
    pub fn silence_limit(mut self, d: Duration) -> Self {
        self.silence_limit_ms = millis(d);
        self
    }

    /// Sets the request timeout; zero disables it.
    #[must_use]
    pub fn request_timeout(mut self, d: Duration) -> Self {
        self.request_timeout_ms = millis(d);
        self
    }

    /// Sets the cancel grace period.
    #[must_use]
    pub fn cancel_grace(mut self, d: Duration) -> Self {
        self.cancel_grace_ms = millis(d);
        self
    }

    fn limit(ms: u64) -> Option<Duration> {
        (ms > 0).then(|| Duration::from_millis(ms))
    }

    pub(crate) fn silence(&self) -> Option<Duration> {
        Self::limit(self.silence_limit_ms)
    }

    pub(crate) fn request(&self) -> Option<Duration> {
        Self::limit(self.request_timeout_ms)
    }

    pub(crate) fn grace(&self) -> Duration {
        Duration::from_millis(self.cancel_grace_ms)
    }
}
