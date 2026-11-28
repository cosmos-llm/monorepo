//! Mid-turn steering: more user input for a backend while its turn runs
//! (`-1131`).
//!
//! Our own loop takes queued input at its next safe point
//! (`cosmos_llm_tool::InputQueue`). A foreign backend can do the same when
//! it keeps an input channel open during the turn, which its spec declares
//! in [`BackendSpec::steering`](crate::BackendSpec::steering):
//!
//! - [`Steering::StdinJsonl`]: stdin stays open, and the prompt and every
//!   later message go in as one stream-json user line each (Claude Code with
//!   `--input-format stream-json`, which the spec adds under
//!   [`Condition::Steering`](crate::Condition::Steering)). Stdin is closed
//!   once the backend reports the end of its turn (a `result` frame), never
//!   on a `tool_use` stop: the model is paused mid-tool and still reading.
//! - [`Steering::Rpc`]: a request on the protocol channel, for ACP agents
//!   that offer one and for pi (`{"type": "steer", "message"}`).
//!
//! A [`SteerHandle`] passed in [`RunOptions::steer`](crate::RunOptions::steer)
//! is the one decision point: [`SteerHandle::inject`] delivers or says why
//! not ([`SteerRefused`]). Each message that reaches the backend is followed
//! by `AgentEvent::InputDelivered`.
//!
//! ```
//! use cosmos_llm_backend::{SteerHandle, SteerRefused};
//!
//! let handle = SteerHandle::new();
//! // Nothing runs yet.
//! assert_eq!(handle.inject("also update the docs"), Err(SteerRefused::NotStarted));
//! ```

use std::sync::{Arc, Mutex, MutexGuard};

use serde::{Deserialize, Serialize};
use tokio::sync::mpsc;

/// How a backend takes more input while a turn runs.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Steering {
    /// It does not: input waits for the next turn.
    #[default]
    None,
    /// Stdin stays open for one stream-json user line per message. The
    /// prompt goes the same way. Needs [`PromptMethod::Stdin`] in the spec.
    ///
    /// [`PromptMethod::Stdin`]: crate::PromptMethod::Stdin
    StdinJsonl,
    /// A request on the protocol channel: for [`StreamFormat::AcpJsonRpc`],
    /// a JSON-RPC request with `{"sessionId", "prompt": [text block]}`; for
    /// [`StreamFormat::PiRpc`], the pi command `{"type": method, "message"}`.
    ///
    /// [`StreamFormat::AcpJsonRpc`]: crate::StreamFormat::AcpJsonRpc
    /// [`StreamFormat::PiRpc`]: crate::StreamFormat::PiRpc
    Rpc {
        /// The request's method.
        method: String,
    },
}

impl Steering {
    /// Whether there is no input channel.
    pub fn is_none(&self) -> bool {
        *self == Self::None
    }
}

/// Why [`SteerHandle::inject`] could not deliver a message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, thiserror::Error)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum SteerRefused {
    /// The backend keeps no input channel open during a turn.
    #[error("the backend takes no input during a turn")]
    RuntimeUnsupported,
    /// The run is over.
    #[error("the run has ended")]
    RunTerminal,
    /// The backend's turn ended and its input was closed; the run is
    /// finishing.
    #[error("the backend's input is closed")]
    StdinClosed,
    /// The run has not started (or not reached its prompt) yet.
    #[error("the run has not started")]
    NotStarted,
}

#[derive(Debug, Default)]
enum State {
    #[default]
    NotStarted,
    Unsupported,
    Open(mpsc::UnboundedSender<String>),
    Closed,
    Terminal,
}

/// Pushes user messages into a running backend turn. Cheap to clone; every
/// clone is the same handle. Pass one in
/// [`RunOptions::steer`](crate::RunOptions::steer) and keep a clone.
///
/// A handle can be used for one run after another; each run resets it.
#[derive(Debug, Clone, Default)]
pub struct SteerHandle(Arc<Mutex<State>>);

impl SteerHandle {
    /// A handle for a run that has not started.
    pub fn new() -> Self {
        Self::default()
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Whether a message would be delivered now, and if not, why.
    ///
    /// # Errors
    ///
    /// The [`SteerRefused`] reason.
    pub fn check(&self) -> Result<(), SteerRefused> {
        classify(&self.lock())
    }

    /// Sends `message` to the running turn.
    ///
    /// `Ok` means it is on its way: the run hands it to the backend's input
    /// and then sends `AgentEvent::InputDelivered`. A message accepted just
    /// as the turn ends may not get there; only `InputDelivered` says it
    /// did.
    ///
    /// # Errors
    ///
    /// [`SteerRefused`] when the run cannot take input now.
    pub fn inject(&self, message: impl Into<String>) -> Result<(), SteerRefused> {
        let state = self.lock();
        classify(&state)?;
        match &*state {
            State::Open(tx) => tx
                .send(message.into())
                .map_err(|_| SteerRefused::StdinClosed),
            // `classify` refused every other state.
            _ => Err(SteerRefused::RunTerminal),
        }
    }

    /// The run opened its input channel; messages arrive on the receiver.
    pub(crate) fn open(&self) -> mpsc::UnboundedReceiver<String> {
        let (tx, rx) = mpsc::unbounded_channel();
        *self.lock() = State::Open(tx);
        rx
    }

    /// This run has no input channel.
    pub(crate) fn unsupported(&self) {
        *self.lock() = State::Unsupported;
    }

    /// The backend's turn ended and its input is closed.
    pub(crate) fn close(&self) {
        let mut state = self.lock();
        if matches!(*state, State::Open(_)) {
            *state = State::Closed;
        }
    }

    /// The run is over.
    pub(crate) fn finish(&self) {
        let mut state = self.lock();
        if !matches!(*state, State::Unsupported) {
            *state = State::Terminal;
        }
    }
}

/// The one decision point: what [`SteerHandle::inject`] would do now.
fn classify(state: &State) -> Result<(), SteerRefused> {
    match state {
        State::Open(tx) if !tx.is_closed() => Ok(()),
        State::Open(_) | State::Closed => Err(SteerRefused::StdinClosed),
        State::NotStarted => Err(SteerRefused::NotStarted),
        State::Unsupported => Err(SteerRefused::RuntimeUnsupported),
        State::Terminal => Err(SteerRefused::RunTerminal),
    }
}

/// The next steered message, or never when there is no channel.
pub(crate) async fn next_message(
    rx: &mut Option<mpsc::UnboundedReceiver<String>>,
) -> Option<String> {
    match rx {
        Some(rx) => rx.recv().await,
        None => std::future::pending().await,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_handle_follows_the_run() {
        let h = SteerHandle::new();
        assert_eq!(h.check(), Err(SteerRefused::NotStarted));
        let mut rx = h.open();
        h.inject("one").unwrap();
        assert_eq!(rx.try_recv().unwrap(), "one");
        h.close();
        assert_eq!(h.inject("two"), Err(SteerRefused::StdinClosed));
        h.finish();
        assert_eq!(h.inject("three"), Err(SteerRefused::RunTerminal));
        h.unsupported();
        h.finish();
        assert_eq!(h.inject("four"), Err(SteerRefused::RuntimeUnsupported));
    }

    #[test]
    fn a_dropped_receiver_reads_as_closed() {
        let h = SteerHandle::new();
        drop(h.open());
        assert_eq!(h.inject("x"), Err(SteerRefused::StdinClosed));
    }
}
