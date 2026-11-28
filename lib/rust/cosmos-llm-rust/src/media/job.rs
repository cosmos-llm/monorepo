//! The data half of an async media job: [`Job`], its [`JobStatus`], the
//! [`JobProgress`] lines a wait reports, and the [`WaitOptions`] that bound
//! it.
//!
//! These are plain serde types, so a host can store jobs and reload them
//! after a restart. Call [`interrupt_in_flight`] on the reloaded set: a job
//! that was queued or running when the process stopped is no longer being
//! watched, and saying so is better than showing it as running forever.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use super::capability::MediaKind;
use super::error::MediaError;

/// Where a job is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum JobStatus {
    /// Accepted, not started.
    Queued,
    /// Generating.
    Running,
    /// Finished; `outputs` holds the assets.
    Done,
    /// The provider reported a failure; `error` says what.
    Failed,
    /// Cancelled at the provider.
    Cancelled,
    /// In flight when the watching process stopped. Its outcome is unknown.
    Interrupted,
}

impl JobStatus {
    /// The `snake_case` name.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Queued => "queued",
            Self::Running => "running",
            Self::Done => "done",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
            Self::Interrupted => "interrupted",
        }
    }

    /// Queued or running.
    pub fn is_in_flight(self) -> bool {
        matches!(self, Self::Queued | Self::Running)
    }

    /// Anything but queued or running: polling it again changes nothing.
    pub fn is_terminal(self) -> bool {
        !self.is_in_flight()
    }
}

/// One finished asset.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MediaOutput {
    /// Where to download it. Often a CDN, not the provider's API.
    pub url: String,
    /// Its media type, when the provider said.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime: Option<String>,
}

impl MediaOutput {
    /// An output at `url`.
    pub fn new(url: impl Into<String>) -> Self {
        Self {
            url: url.into(),
            mime: None,
        }
    }

    /// Sets the media type.
    #[must_use]
    pub fn with_mime(mut self, mime: impl Into<String>) -> Self {
        self.mime = Some(mime.into());
        self
    }
}

/// An async media generation job.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Job {
    /// The provider's job id.
    pub id: String,
    /// Which backend owns it.
    pub provider: String,
    /// The model it runs on.
    pub model: String,
    /// What it makes.
    pub kind: MediaKind,
    /// Where it is.
    pub status: JobStatus,
    /// The status as the provider spelled it, for diagnostics.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_status: Option<String>,
    /// Where to poll, when the provider gave a URL.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub poll_url: Option<String>,
    /// Fraction done, `0.0..=1.0`, when the provider reports it. `None` is
    /// "not reported", not "nothing done".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<f64>,
    /// When it was submitted, in milliseconds since the Unix epoch.
    pub created_at_ms: u64,
    /// The finished assets.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub outputs: Vec<MediaOutput>,
    /// Why it failed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<MediaError>,
}

impl Job {
    /// A queued job created now.
    pub fn new(
        id: impl Into<String>,
        provider: impl Into<String>,
        model: impl Into<String>,
        kind: MediaKind,
    ) -> Self {
        Self {
            id: id.into(),
            provider: provider.into(),
            model: model.into(),
            kind,
            status: JobStatus::Queued,
            provider_status: None,
            poll_url: None,
            progress: None,
            created_at_ms: now_unix_ms(),
            outputs: Vec::new(),
            error: None,
        }
    }

    /// Sets the status.
    #[must_use]
    pub fn with_status(mut self, status: JobStatus) -> Self {
        self.status = status;
        self
    }

    /// Sets the poll URL.
    #[must_use]
    pub fn with_poll_url(mut self, url: impl Into<String>) -> Self {
        self.poll_url = Some(url.into());
        self
    }

    /// Sets the creation time.
    #[must_use]
    pub fn with_created_at_ms(mut self, ms: u64) -> Self {
        self.created_at_ms = ms;
        self
    }
}

/// Marks every queued or running job [`JobStatus::Interrupted`], for a set
/// reloaded after a restart. Returns how many changed.
///
/// ```
/// use cosmos_llm::media::{interrupt_in_flight, Job, JobStatus, MediaKind};
///
/// let mut jobs = vec![
///     Job::new("a", "p", "m", MediaKind::Video).with_status(JobStatus::Running),
///     Job::new("b", "p", "m", MediaKind::Video).with_status(JobStatus::Done),
/// ];
/// assert_eq!(interrupt_in_flight(&mut jobs), 1);
/// assert_eq!(jobs[0].status, JobStatus::Interrupted);
/// assert_eq!(jobs[1].status, JobStatus::Done);
/// ```
pub fn interrupt_in_flight(jobs: &mut [Job]) -> usize {
    let mut changed = 0;
    for job in jobs.iter_mut().filter(|j| j.status.is_in_flight()) {
        job.status = JobStatus::Interrupted;
        job.error = Some(
            MediaError::new(
                super::error::codes::INTERRUPTED,
                format!(
                    "media job {} was in flight when the process stopped",
                    job.id
                ),
            )
            .with_job(job.id.clone()),
        );
        changed += 1;
    }
    changed
}

/// One progress report from a wait.
///
/// The first goes out before the first poll, so a host that kills a silent
/// pipe after a minute or two hears from the wait at once.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct JobProgress {
    /// The job.
    pub job_id: String,
    /// Its status.
    pub status: JobStatus,
    /// Fraction done, when reported.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<f64>,
    /// Time since the wait started, in milliseconds.
    pub elapsed_ms: u64,
    /// One line for a person.
    pub line: String,
}

impl JobProgress {
    /// A report on `job` after `elapsed`.
    pub fn of(job: &Job, elapsed: Duration) -> Self {
        let elapsed_ms = u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX);
        let pct = job
            .progress
            .map(|p| format!(" {:.0}%", (p * 100.0).clamp(0.0, 100.0)))
            .unwrap_or_default();
        let line = if elapsed_ms == 0 {
            format!(
                "media job {} ({}) accepted, status={}{pct}; polling",
                job.id,
                job.model,
                job.status.as_str()
            )
        } else {
            format!(
                "media job {} status={}{pct} (elapsed {}s)",
                job.id,
                job.status.as_str(),
                elapsed_ms / 1000
            )
        };
        Self {
            job_id: job.id.clone(),
            status: job.status,
            progress: job.progress,
            elapsed_ms,
            line,
        }
    }
}

/// The default poll ceiling: 12 minutes.
pub const DEFAULT_POLL_CEILING_MS: u64 = 12 * 60 * 1000;

/// The default wait between polls: 5 seconds.
pub const DEFAULT_POLL_INTERVAL_MS: u64 = 5_000;

/// The default setting name a timeout tells the reader to raise.
pub const DEFAULT_CEILING_SETTING: &str = "media.poll_ceiling_ms";

/// How long to wait for a job, and how often to poll.
///
/// Serde shape (every field optional):
///
/// ```json
/// {"ceiling_ms": 720000, "poll_interval_ms": 5000, "setting": "media.poll_ceiling_ms"}
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
#[non_exhaustive]
pub struct WaitOptions {
    /// Give up after this long, in milliseconds.
    pub ceiling_ms: u64,
    /// Wait this long between polls, unless the provider asks for another
    /// delay (`Retry-After`).
    pub poll_interval_ms: u64,
    /// The setting a timeout names as the one to raise. Name the host's own
    /// config key for the ceiling.
    pub setting: String,
}

impl Default for WaitOptions {
    fn default() -> Self {
        Self {
            ceiling_ms: DEFAULT_POLL_CEILING_MS,
            poll_interval_ms: DEFAULT_POLL_INTERVAL_MS,
            setting: DEFAULT_CEILING_SETTING.to_owned(),
        }
    }
}

fn ms(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}

impl WaitOptions {
    /// The defaults: a 12-minute ceiling, polling every 5 seconds.
    pub fn new() -> Self {
        Self::default()
    }

    /// Sets the ceiling.
    #[must_use]
    pub fn ceiling(mut self, limit: Duration) -> Self {
        self.ceiling_ms = ms(limit);
        self
    }

    /// Sets the poll interval.
    #[must_use]
    pub fn poll_interval(mut self, every: Duration) -> Self {
        self.poll_interval_ms = ms(every);
        self
    }

    /// Sets the setting name a timeout reports.
    #[must_use]
    pub fn setting(mut self, name: impl Into<String>) -> Self {
        self.setting = name.into();
        self
    }

    /// Lowers the ceiling to `remaining` when that is sooner, naming
    /// `setting` as the limit to raise. For a wait inside a run with
    /// deadlines: pass the time the run has left and the deadline's config
    /// key (`cosmos_llm_tool::deadline::DeadlineClock::remaining` gives
    /// both), so a timeout blames the limit that actually cut it short.
    ///
    /// ```
    /// use std::time::Duration;
    /// use cosmos_llm::media::WaitOptions;
    ///
    /// let w = WaitOptions::new().bounded_by(Duration::from_secs(90), "deadlines.total_ms");
    /// assert_eq!(w.ceiling_ms, 90_000);
    /// assert_eq!(w.setting, "deadlines.total_ms");
    /// let w = WaitOptions::new().bounded_by(Duration::from_secs(3600), "deadlines.total_ms");
    /// assert_eq!(w.setting, "media.poll_ceiling_ms");
    /// ```
    #[must_use]
    pub fn bounded_by(mut self, remaining: Duration, setting: impl Into<String>) -> Self {
        let remaining = ms(remaining);
        if remaining < self.ceiling_ms {
            self.ceiling_ms = remaining;
            self.setting = setting.into();
        }
        self
    }
}

/// Milliseconds since the Unix epoch, from the system clock.
pub fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(ms)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn statuses_split_into_in_flight_and_terminal() {
        assert!(JobStatus::Queued.is_in_flight() && JobStatus::Running.is_in_flight());
        for s in [
            JobStatus::Done,
            JobStatus::Failed,
            JobStatus::Cancelled,
            JobStatus::Interrupted,
        ] {
            assert!(s.is_terminal(), "{s:?}");
        }
    }

    #[test]
    fn interrupted_jobs_carry_a_retry_later_error() {
        let mut jobs = vec![Job::new("a", "p", "m", MediaKind::Image)];
        interrupt_in_flight(&mut jobs);
        let err = jobs[0].error.as_ref().unwrap();
        assert_eq!(err.next_step, Some(super::super::NextStep::RetryLater));
        assert_eq!(err.job_id.as_deref(), Some("a"));
    }

    #[test]
    fn the_first_progress_line_says_accepted() {
        let mut job = Job::new("j", "p", "wan", MediaKind::Video);
        assert!(JobProgress::of(&job, Duration::ZERO)
            .line
            .contains("accepted"));
        job.status = JobStatus::Running;
        job.progress = Some(0.4);
        let p = JobProgress::of(&job, Duration::from_secs(12));
        assert_eq!(p.line, "media job j status=running 40% (elapsed 12s)");
    }

    #[test]
    fn wait_options_default_to_twelve_minutes() {
        let w: WaitOptions = serde_json::from_str("{}").unwrap();
        assert_eq!(w, WaitOptions::default());
        assert_eq!(w.ceiling_ms, 720_000);
    }
}
