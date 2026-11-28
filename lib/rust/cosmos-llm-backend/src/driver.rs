//! What the protocol drivers ([`crate::codex_app`], [`crate::pi_rpc`])
//! share: their limits, and the line channel to the process.
//!
//! ## Process lifetime
//!
//! Both servers outlive a turn: the Codex app-server waits for the next
//! `turn/start`, and pi stays up after `agent_end`. So once the turn is
//! over (or the run fails or is cancelled) a driver ends the process the
//! same way every time ([`BackendProcess::shutdown`]):
//!
//! 1. close stdin, which both treat as "the host is done";
//! 2. wait [`DriverSettings::exit_grace_ms`] for it to exit;
//! 3. send `SIGTERM` and wait [`DriverSettings::term_grace_ms`];
//! 4. kill it.
//!
//! [`ExitInfo::signal`](crate::ExitInfo::signal) says which step ended it.
//!
//! ## Watchdog and timeouts
//!
//! As for ACP: [`DriverSettings::silence_limit_ms`] fails a run whose
//! process prints nothing for that long (time spent waiting on our approver
//! or a person does not count), and requests other than the prompt time
//! out after [`DriverSettings::request_timeout_ms`]. Both failures are
//! marked retryable.

use std::collections::VecDeque;
use std::time::Duration;

use cosmos_llm::CancellationToken;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::AsyncWriteExt;
use tokio::process::ChildStdin;
use tokio::sync::mpsc;
use tokio::time::Instant;

use crate::framer::{Frame, JsonLines};
use crate::process::{BackendProcess, ExitInfo};
use crate::steer::next_message;

/// Limits for a protocol-driver run.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::DriverSettings;
/// use std::time::Duration;
///
/// let s = DriverSettings::default().exit_grace(Duration::from_millis(200));
/// assert_eq!(s.exit_grace_ms, 200);
/// assert_eq!(DriverSettings::default().unarchive_timeout_ms, 1_500);
/// ```
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DriverSettings {
    /// Fail when the process prints nothing for this long, in
    /// milliseconds. 0 disables it.
    #[serde(default = "default_silence")]
    pub silence_limit_ms: u64,
    /// How long a request other than the prompt may take, in milliseconds.
    /// 0 disables it.
    #[serde(default = "default_request")]
    pub request_timeout_ms: u64,
    /// After asking the turn to stop (`turn/interrupt`, pi's `abort`), how
    /// long it has to end before the process is shut down, in milliseconds.
    #[serde(default = "default_grace")]
    pub cancel_grace_ms: u64,
    /// After closing stdin, how long the process has to exit before
    /// `SIGTERM`, in milliseconds.
    #[serde(default = "default_grace")]
    pub exit_grace_ms: u64,
    /// After `SIGTERM`, how long before it is killed, in milliseconds.
    #[serde(default = "default_term")]
    pub term_grace_ms: u64,
    /// How long `thread/unarchive` may take before the Codex driver gives
    /// up on an archived thread, in milliseconds.
    #[serde(default = "default_unarchive")]
    pub unarchive_timeout_ms: u64,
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

fn default_term() -> u64 {
    2_000
}

fn default_unarchive() -> u64 {
    1_500
}

impl Default for DriverSettings {
    fn default() -> Self {
        Self {
            silence_limit_ms: default_silence(),
            request_timeout_ms: default_request(),
            cancel_grace_ms: default_grace(),
            exit_grace_ms: default_grace(),
            term_grace_ms: default_term(),
            unarchive_timeout_ms: default_unarchive(),
        }
    }
}

fn millis(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}

impl DriverSettings {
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

    /// Sets how long the process has to exit once stdin is closed.
    #[must_use]
    pub fn exit_grace(mut self, d: Duration) -> Self {
        self.exit_grace_ms = millis(d);
        self
    }

    /// Sets how long the process has after `SIGTERM`.
    #[must_use]
    pub fn term_grace(mut self, d: Duration) -> Self {
        self.term_grace_ms = millis(d);
        self
    }

    /// Sets the `thread/unarchive` timeout.
    #[must_use]
    pub fn unarchive_timeout(mut self, d: Duration) -> Self {
        self.unarchive_timeout_ms = millis(d);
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

    pub(crate) fn cancel_grace_d(&self) -> Duration {
        Duration::from_millis(self.cancel_grace_ms)
    }

    pub(crate) fn unarchive(&self) -> Duration {
        Duration::from_millis(self.unarchive_timeout_ms)
    }
}

/// What woke [`Wire::next`].
#[derive(Debug)]
pub(crate) enum Got {
    /// A JSON message.
    Msg(Value),
    /// A line that is not JSON.
    Text(String),
    /// stdout closed.
    Eof,
    /// The cancellation token fired (reported once).
    Cancel,
    /// The caller's deadline passed.
    Deadline,
    /// Nothing was printed for the silence limit.
    Silent,
    /// A steered message, or `None` once the handle's channel closed.
    Steer(Option<String>),
    /// Reading the pipe failed.
    Io(std::io::Error),
}

/// The line channel to a protocol process.
pub(crate) struct Wire {
    process: BackendProcess,
    stdin: Option<ChildStdin>,
    framer: JsonLines,
    queue: VecDeque<Frame>,
    buf: Vec<u8>,
    last_activity: Instant,
    settings: DriverSettings,
    cancel: CancellationToken,
    cancel_seen: bool,
    eof: bool,
}

impl Wire {
    pub(crate) fn new(
        mut process: BackendProcess,
        settings: DriverSettings,
        cancel: CancellationToken,
    ) -> Self {
        let stdin = process.take_stdin();
        Self {
            process,
            stdin,
            framer: JsonLines::new(),
            queue: VecDeque::new(),
            buf: vec![0u8; 16 * 1024],
            last_activity: Instant::now(),
            settings,
            cancel,
            cancel_seen: false,
            eof: false,
        }
    }

    pub(crate) fn settings(&self) -> &DriverSettings {
        &self.settings
    }

    pub(crate) fn cancel_token(&self) -> &CancellationToken {
        &self.cancel
    }

    /// Whether the cancellation token has fired.
    pub(crate) fn cancelled(&self) -> bool {
        self.cancel_seen
    }

    /// Time spent on our side (an approver, a person) is not silence.
    pub(crate) fn touch(&mut self) {
        self.last_activity = Instant::now();
    }

    /// Writes one JSON line.
    pub(crate) async fn write(&mut self, msg: &Value) -> std::io::Result<()> {
        let Some(stdin) = self.stdin.as_mut() else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "the backend's stdin is closed",
            ));
        };
        let mut line = msg.to_string().into_bytes();
        line.push(b'\n');
        stdin.write_all(&line).await?;
        stdin.flush().await
    }

    /// The next thing that happens: a line, the token, the deadline, the
    /// silence limit, or a steered message when `steer` is given.
    pub(crate) async fn next(
        &mut self,
        deadline: Option<Instant>,
        steer: Option<&mut Option<mpsc::UnboundedReceiver<String>>>,
    ) -> Got {
        let steering = steer.is_some();
        let mut none = None;
        let rx = match steer {
            Some(r) => r,
            None => &mut none,
        };
        loop {
            if let Some(f) = self.queue.pop_front() {
                return match f {
                    Frame::Json(v) => Got::Msg(v),
                    Frame::Text(t) => Got::Text(t),
                };
            }
            if self.eof {
                return Got::Eof;
            }
            let silence = self.settings.silence().map(|d| self.last_activity + d);
            let wake = [deadline, silence].into_iter().flatten().min();
            enum W {
                Read(std::io::Result<usize>),
                Cancel,
                Timer,
                Steer(Option<String>),
            }
            let woke = {
                let read = self.process.read(&mut self.buf);
                let cancelled = self.cancel.cancelled();
                let timer = tokio::time::sleep_until(wake.unwrap_or_else(Instant::now));
                let steer = next_message(&mut *rx);
                tokio::select! {
                    r = read => W::Read(r),
                    () = cancelled, if !self.cancel_seen => W::Cancel,
                    () = timer, if wake.is_some() => W::Timer,
                    m = steer, if steering => W::Steer(m),
                }
            };
            match woke {
                W::Read(Err(e)) => return Got::Io(e),
                W::Read(Ok(0)) => {
                    self.eof = true;
                    let rest = self.framer.finish();
                    self.enqueue(rest);
                }
                W::Read(Ok(n)) => {
                    self.last_activity = Instant::now();
                    let frames = self.framer.push(&self.buf[..n]);
                    self.enqueue(frames);
                }
                W::Cancel => {
                    self.cancel_seen = true;
                    return Got::Cancel;
                }
                W::Steer(m) => return Got::Steer(m),
                W::Timer => {
                    let now = Instant::now();
                    if deadline.is_some_and(|d| now >= d) {
                        return Got::Deadline;
                    }
                    if silence.is_some_and(|s| now >= s) {
                        return Got::Silent;
                    }
                }
            }
        }
    }

    fn enqueue(&mut self, frames: Vec<Frame>) {
        for f in frames {
            match &f {
                Frame::Text(t) if t.trim().is_empty() => {}
                _ => self.queue.push_back(f),
            }
        }
    }

    /// Ends the process by the lifetime rules in the [module docs](self).
    pub(crate) async fn shutdown(self) -> std::io::Result<ExitInfo> {
        let Self {
            process,
            stdin,
            settings,
            ..
        } = self;
        drop(stdin);
        process
            .shutdown(
                Duration::from_millis(settings.exit_grace_ms),
                Duration::from_millis(settings.term_grace_ms),
            )
            .await
    }

    /// Kills the process at once (a fatal protocol error) and collects its
    /// exit.
    pub(crate) async fn kill(self) -> std::io::Result<ExitInfo> {
        let Self {
            mut process, stdin, ..
        } = self;
        drop(stdin);
        process.kill().await;
        process.wait_or_kill(Some(Duration::from_secs(2))).await
    }
}

/// Whether the provider-error pattern table calls the message transient.
pub(crate) fn transient(message: &str) -> bool {
    use cosmos_llm::FailureCategory as C;
    cosmos_llm::classify_text(message).is_some_and(|r| {
        matches!(
            r.category,
            C::RateLimit | C::Server | C::Timeout | C::Network | C::Streaming
        )
    })
}

/// Why a driver stopped before its turn ended.
#[derive(Debug)]
pub(crate) enum Halt {
    /// The server answered a request with an error.
    Rpc(crate::jsonrpc::RpcError),
    /// The server's answer made no sense, or it refused the prompt.
    Protocol(String),
    /// stdout closed.
    Eof,
    /// The silence watchdog fired.
    Silent,
    /// A request ran past its timeout.
    TimedOut,
    /// Cancelled, and the grace period ran out (or nothing ran yet).
    Cancelled,
    /// Reading or writing the pipes failed.
    Io(std::io::Error),
}

impl From<std::io::Error> for Halt {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}

/// The `Error` message for a halt, and whether it is worth retrying.
pub(crate) fn describe(backend: &str, stage: &str, halt: Halt, stderr: &str) -> (String, bool) {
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
        Halt::Protocol(m) => {
            let retry = transient(&m);
            (format!("{backend} {stage}: {m}"), retry)
        }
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

/// Sends events, ignoring a dropped receiver.
pub(crate) async fn send(
    tx: &mpsc::Sender<cosmos_llm_tool::AgentEvent>,
    events: Vec<cosmos_llm_tool::AgentEvent>,
) {
    for e in events {
        let _ = tx.send(e).await;
    }
}

/// The denial text the model sees.
pub(crate) fn denial_text(reason: Option<&String>) -> String {
    match reason {
        Some(r) => format!("User denied: {r}"),
        None => "User denied this tool call.".to_owned(),
    }
}
