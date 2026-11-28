//! Media failures that say what to do next.
//!
//! A [`MediaError`] carries a stable `code`, what the failure is about
//! ([`Subject`]), whether retrying the same call could succeed, and a
//! [`NextStep`] for whoever reads it. `retryable` and `next_step` are
//! optional on purpose: `None` means "not proven", never "no". The same rule
//! as the usage provenance in `lib/TODO/-1123`: a guess presented as a fact
//! sends a user off to reword a prompt when the provider was down.
//!
//! [`next_step_for`] classifies from the strongest evidence first: a code the
//! producer published, then a real HTTP status, then the producer's own
//! retry verdict. Anything left is `None`.
//!
//! The text a provider sent back is kept apart from ours, in
//! `provider_message`. It is external text: a tool that hands it to a model
//! should wrap it in `cosmos_llm_tool::untrusted::UntrustedContent`.

use std::fmt;
use std::time::Duration;

use serde::{Deserialize, Serialize};

use super::job::JobStatus;
use crate::egress::EgressDenial;

/// Stable error codes. A code is a contract; the message is not.
pub mod codes {
    /// Waiting passed its ceiling.
    pub const POLL_TIMEOUT: &str = "poll_timeout";
    /// The caller cancelled the wait.
    pub const CANCELLED: &str = "cancelled";
    /// The job was cancelled at the provider.
    pub const JOB_CANCELLED: &str = "job_cancelled";
    /// The job was in flight when the process stopped.
    pub const INTERRUPTED: &str = "interrupted";
    /// The egress policy denied the request. Nothing was sent.
    pub const EGRESS_DENIED: &str = "egress_denied";
    /// The model does not make this kind of media.
    pub const KIND_MISMATCH: &str = "kind_mismatch";
    /// The model is not available at this provider.
    pub const MODEL_UNAVAILABLE: &str = "model_unavailable";
    /// The provider refused the content.
    pub const SAFETY_REJECTION: &str = "safety_rejection";
    /// Credit is spent.
    pub const INSUFFICIENT_CREDIT: &str = "insufficient_credit";
    /// A free benefit ended before dispatch; a new request would be paid.
    pub const WAIVER_UNAVAILABLE: &str = "waiver_unavailable";
    /// The provider throttled the request.
    pub const RATE_LIMITED: &str = "rate_limited";
    /// An HTTP error status with no more specific code.
    pub const HTTP_STATUS: &str = "http_status";
    /// The connection failed before a response arrived.
    pub const TRANSPORT: &str = "transport";
    /// The response could not be read.
    pub const INVALID_RESPONSE: &str = "invalid_response";
    /// The provider reported the job failed, with no more specific code.
    pub const JOB_FAILED: &str = "job_failed";
    /// The job finished with nothing to download.
    pub const NO_OUTPUT: &str = "no_output";
    /// The backend cannot do this (cancel, say).
    pub const UNSUPPORTED: &str = "unsupported";
}

/// What a failure is about.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Subject {
    /// The prompt.
    Prompt,
    /// A reference image the request sent.
    InputImage,
    /// The image the provider made (refused after generation).
    OutputImage,
}

/// The one thing a failure's reader should do next.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum NextStep {
    /// The request itself was refused: reword it or change the image.
    ReviseRequest,
    /// This model cannot serve the request; another one can.
    SwitchModel,
    /// A credential, endpoint or policy setting is missing or wrong.
    OpenSettings,
    /// Credit is spent; retrying cannot bring it back.
    AddCredit,
    /// A new request would be paid; ask before sending it.
    ConfirmPaidResubmission,
    /// Transient: throttling, an upstream wobble, a timeout.
    RetryLater,
    /// Nothing the user can do; ours or the provider's to fix.
    ContactSupport,
}

impl NextStep {
    /// The `snake_case` name.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ReviseRequest => "revise_request",
            Self::SwitchModel => "switch_model",
            Self::OpenSettings => "open_settings",
            Self::AddCredit => "add_credit",
            Self::ConfirmPaidResubmission => "confirm_paid_resubmission",
            Self::RetryLater => "retry_later",
            Self::ContactSupport => "contact_support",
        }
    }
}

/// Classifies a failure into a next step, from the strongest evidence
/// first: `code`, then `status`, then `retryable`. `None` when nothing
/// proves one.
///
/// ```
/// use cosmos_llm::media::{codes, next_step_for, NextStep};
///
/// assert_eq!(next_step_for(codes::SAFETY_REJECTION, None, None), Some(NextStep::ReviseRequest));
/// assert_eq!(next_step_for(codes::HTTP_STATUS, Some(402), None), Some(NextStep::AddCredit));
/// assert_eq!(next_step_for(codes::HTTP_STATUS, Some(400), None), None);
/// assert_eq!(next_step_for("mystery", None, Some(true)), Some(NextStep::RetryLater));
/// ```
pub fn next_step_for(code: &str, status: Option<u16>, retryable: Option<bool>) -> Option<NextStep> {
    let by_code = match code {
        codes::SAFETY_REJECTION => Some(NextStep::ReviseRequest),
        codes::KIND_MISMATCH | codes::MODEL_UNAVAILABLE => Some(NextStep::SwitchModel),
        codes::EGRESS_DENIED => Some(NextStep::OpenSettings),
        codes::INSUFFICIENT_CREDIT => Some(NextStep::AddCredit),
        codes::WAIVER_UNAVAILABLE => Some(NextStep::ConfirmPaidResubmission),
        codes::RATE_LIMITED | codes::POLL_TIMEOUT | codes::INTERRUPTED => {
            Some(NextStep::RetryLater)
        }
        _ => None,
    };
    by_code
        .or_else(|| status.and_then(next_step_for_status))
        .or_else(|| (retryable == Some(true)).then_some(NextStep::RetryLater))
}

fn next_step_for_status(status: u16) -> Option<NextStep> {
    match status {
        401 | 403 => Some(NextStep::OpenSettings),
        402 => Some(NextStep::AddCredit),
        404 => Some(NextStep::SwitchModel),
        408 | 425 | 429 | 500..=599 => Some(NextStep::RetryLater),
        _ => None,
    }
}

/// Whether a status proves a retry could or could not help.
fn retryable_for_status(status: u16) -> Option<bool> {
    match status {
        408 | 425 | 429 | 500..=599 => Some(true),
        400 | 401 | 402 | 403 | 404 | 422 => Some(false),
        _ => None,
    }
}

/// Why waiting stopped at the ceiling, with what a reader needs to act.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PollTimeout {
    /// Time spent waiting, in milliseconds.
    pub elapsed_ms: u64,
    /// The job's status at the last successful poll.
    pub last_status: JobStatus,
    /// The ceiling that passed, in milliseconds.
    pub ceiling_ms: u64,
    /// The setting to raise if jobs legitimately take longer.
    pub setting: String,
}

/// A media failure. See the [module docs](self).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MediaError {
    /// A stable code from [`codes`], or a provider's own.
    pub code: String,
    /// One line for a person, written by us.
    pub message: String,
    /// What the failure is about, when known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subject: Option<Subject>,
    /// Whether the same call could succeed if repeated. `None` is "not
    /// proven".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retryable: Option<bool>,
    /// What to do next. `None` is "not proven".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_step: Option<NextStep>,
    /// The HTTP status, when there was one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<u16>,
    /// A delay the provider asked for (`Retry-After`), in milliseconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_ms: Option<u32>,
    /// What the provider said, verbatim and truncated. Untrusted text.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_message: Option<String>,
    /// The job, when the failure belongs to one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub job_id: Option<String>,
    /// Details of a [`codes::POLL_TIMEOUT`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout: Option<Box<PollTimeout>>,
}

/// Longest provider message kept, in characters.
const PROVIDER_MESSAGE_CHARS: usize = 500;

fn truncate(text: &str) -> String {
    let text = text.trim();
    if text.chars().count() <= PROVIDER_MESSAGE_CHARS {
        text.to_owned()
    } else {
        let mut out: String = text.chars().take(PROVIDER_MESSAGE_CHARS).collect();
        out.push('…');
        out
    }
}

fn secs(ms: u64) -> String {
    let s = ms as f64 / 1000.0;
    if ms % 1000 == 0 {
        format!("{}s", ms / 1000)
    } else {
        format!("{s:.1}s")
    }
}

impl MediaError {
    /// An error with `code` and `message`, its next step classified from the
    /// code alone.
    pub fn new(code: impl Into<String>, message: impl Into<String>) -> Self {
        let code = code.into();
        let next_step = next_step_for(&code, None, None);
        Self {
            code,
            message: message.into(),
            subject: None,
            retryable: None,
            next_step,
            status: None,
            retry_after_ms: None,
            provider_message: None,
            job_id: None,
            timeout: None,
        }
    }

    /// An HTTP error response. `what` names the call (`"submit"`,
    /// `"poll"`, `"download"`). 429 becomes [`codes::RATE_LIMITED`]; other
    /// statuses [`codes::HTTP_STATUS`].
    pub fn from_status(what: &str, status: u16, body: &str, retry_after: Option<Duration>) -> Self {
        let code = if status == 429 {
            codes::RATE_LIMITED
        } else {
            codes::HTTP_STATUS
        };
        let retryable = retryable_for_status(status);
        let mut err = Self::new(code, format!("media {what} failed with HTTP {status}"));
        err.status = Some(status);
        err.retryable = retryable;
        err.next_step = next_step_for(code, Some(status), retryable);
        err.retry_after_ms = retry_after.map(|d| u32::try_from(d.as_millis()).unwrap_or(u32::MAX));
        if !body.trim().is_empty() {
            err.provider_message = Some(truncate(body));
        }
        err
    }

    /// A connection failure. `idempotent` says whether the call is safe to
    /// repeat (a GET): a failed submit may still have reached the provider
    /// and been billed, so its `retryable` stays unproven.
    pub fn transport(what: &str, detail: impl fmt::Display, idempotent: bool) -> Self {
        let mut err = Self::new(codes::TRANSPORT, format!("media {what} failed: {detail}"));
        if idempotent {
            err.retryable = Some(true);
            err.next_step = Some(NextStep::RetryLater);
        }
        err
    }

    /// A response that could not be read.
    pub fn invalid_response(what: &str, detail: impl fmt::Display) -> Self {
        Self::new(
            codes::INVALID_RESPONSE,
            format!("media {what} returned an unreadable response: {detail}"),
        )
    }

    /// The egress policy said no. Nothing was sent.
    pub fn egress(denial: &EgressDenial) -> Self {
        let mut err = Self::new(
            codes::EGRESS_DENIED,
            format!("media egress denied: {denial}"),
        );
        err.retryable = Some(false);
        err
    }

    /// The model makes `has`, not `wanted`.
    pub fn kind_mismatch(model: &str, wanted: super::MediaKind, has: super::MediaKind) -> Self {
        let mut err = Self::new(
            codes::KIND_MISMATCH,
            format!("model {model} makes {has}, not {wanted}"),
        );
        err.retryable = Some(false);
        err
    }

    /// Waiting stopped at the ceiling. The message says how long it waited,
    /// the last status, the ceiling, and the setting to raise.
    ///
    /// The job may still finish: wait on the same [`Job`](super::Job) again
    /// rather than submitting a new, paid one.
    pub fn poll_timeout(job_id: &str, timeout: PollTimeout) -> Self {
        let message = format!(
            "media job {job_id} timed out after {} waiting for it to finish \
             (last status: {}, ceiling {}); if jobs legitimately take longer, raise {}",
            secs(timeout.elapsed_ms),
            timeout.last_status.as_str(),
            secs(timeout.ceiling_ms),
            timeout.setting,
        );
        let mut err = Self::new(codes::POLL_TIMEOUT, message);
        err.job_id = Some(job_id.to_owned());
        err.timeout = Some(Box::new(timeout));
        err
    }

    /// The caller cancelled the wait. The job itself may still be running.
    pub fn cancelled(job_id: &str) -> Self {
        let mut err = Self::new(
            codes::CANCELLED,
            format!("waiting for media job {job_id} was cancelled"),
        );
        err.job_id = Some(job_id.to_owned());
        err
    }

    /// Sets the subject.
    #[must_use]
    pub fn with_subject(mut self, subject: Subject) -> Self {
        self.subject = Some(subject);
        self
    }

    /// Sets the job id.
    #[must_use]
    pub fn with_job(mut self, job_id: impl Into<String>) -> Self {
        self.job_id = Some(job_id.into());
        self
    }

    /// Sets the provider's message (truncated).
    #[must_use]
    pub fn with_provider_message(mut self, text: &str) -> Self {
        self.provider_message = Some(truncate(text));
        self
    }

    /// Sets `retryable` and reclassifies the next step if none was proven.
    #[must_use]
    pub fn with_retryable(mut self, retryable: bool) -> Self {
        self.retryable = Some(retryable);
        if self.next_step.is_none() {
            self.next_step = next_step_for(&self.code, self.status, self.retryable);
        }
        self
    }

    /// Sets the next step.
    #[must_use]
    pub fn with_next_step(mut self, step: NextStep) -> Self {
        self.next_step = Some(step);
        self
    }
}

impl fmt::Display for MediaError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)?;
        if let Some(step) = self.next_step {
            write!(f, " [next step: {}]", step.as_str())?;
        }
        Ok(())
    }
}

impl std::error::Error for MediaError {}

impl retry_policy::Retryable for MediaError {
    /// Only a proven `retryable`. An unproven one is not retried: a retry
    /// may be a second bill.
    fn is_retryable(&self) -> bool {
        self.retryable == Some(true)
    }

    fn retry_after(&self) -> Option<Duration> {
        self.retry_after_ms
            .map(|ms| Duration::from_millis(u64::from(ms)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn statuses_classify_and_unknowns_stay_unknown() {
        let e = MediaError::from_status("submit", 401, "bad key", None);
        assert_eq!(e.next_step, Some(NextStep::OpenSettings));
        assert_eq!(e.retryable, Some(false));
        let e = MediaError::from_status("poll", 503, "", Some(Duration::from_secs(3)));
        assert_eq!(e.next_step, Some(NextStep::RetryLater));
        assert_eq!(e.retryable, Some(true));
        assert_eq!(e.retry_after_ms, Some(3000));
        assert!(e.provider_message.is_none());
        let e = MediaError::from_status("poll", 429, "slow down", None);
        assert_eq!(e.code, codes::RATE_LIMITED);
        let e = MediaError::from_status("submit", 418, "teapot", None);
        assert_eq!((e.retryable, e.next_step), (None, None));
        assert_eq!(e.provider_message.as_deref(), Some("teapot"));
    }

    #[test]
    fn a_failed_submit_is_not_proven_retryable() {
        let submit = MediaError::transport("submit", "connection reset", false);
        assert_eq!((submit.retryable, submit.next_step), (None, None));
        let poll = MediaError::transport("poll", "connection reset", true);
        assert_eq!(poll.retryable, Some(true));
        use retry_policy::Retryable;
        assert!(!submit.is_retryable() && poll.is_retryable());
    }

    #[test]
    fn the_code_outranks_the_status() {
        let e = MediaError::new(codes::SAFETY_REJECTION, "refused").with_subject(Subject::Prompt);
        assert_eq!(e.next_step, Some(NextStep::ReviseRequest));
        assert_eq!(
            next_step_for(codes::INSUFFICIENT_CREDIT, Some(500), Some(true)),
            Some(NextStep::AddCredit)
        );
        assert_eq!(
            next_step_for(codes::WAIVER_UNAVAILABLE, None, None),
            Some(NextStep::ConfirmPaidResubmission)
        );
    }

    #[test]
    fn a_timeout_names_the_elapsed_time_last_status_ceiling_and_setting() {
        let e = MediaError::poll_timeout(
            "job-1",
            PollTimeout {
                elapsed_ms: 720_000,
                last_status: JobStatus::Running,
                ceiling_ms: 720_000,
                setting: "media.poll_ceiling_ms".into(),
            },
        );
        let text = e.to_string();
        for part in [
            "after 720s",
            "last status: running",
            "ceiling 720s",
            "raise media.poll_ceiling_ms",
            "[next step: retry_later]",
        ] {
            assert!(text.contains(part), "{text} lacks {part}");
        }
    }

    #[test]
    fn long_provider_messages_are_truncated() {
        let e = MediaError::new(codes::JOB_FAILED, "x").with_provider_message(&"a".repeat(2000));
        assert_eq!(e.provider_message.unwrap().chars().count(), 501);
    }
}
