//! Driving a job: submit, poll until done, download. Behind the `media`
//! feature.
//!
//! A [`JobBackend`] does the provider's half: one HTTP call per method, no
//! loops, no sleeping. [`MediaClient`] does the rest the same way for every
//! backend:
//!
//! - **Submit** checks the [`EgressPolicy`] (route
//!   [`EgressRoute::Media`]), snaps the request to the model's
//!   [`MediaCapability`] and reports the [`Adjustment`]s, and calls the
//!   backend once. A submit is never retried here: it may be billed even
//!   when its response is lost, so resubmitting is the caller's decision.
//! - **Wait** sends a [`JobProgress`] at once, then polls every
//!   `poll_interval_ms`, or after the delay the provider asked for
//!   (`Retry-After`). A poll that fails retryably is retried on the
//!   client's [`RetryPolicy`]; anything else ends the wait. Past
//!   `ceiling_ms` it fails with [`codes::POLL_TIMEOUT`], naming the elapsed
//!   time, the last status, the ceiling and the setting to raise. Time is
//!   `tokio::time`, so tests run on a paused clock.
//! - **Download** checks the policy against the asset URL's origin (route
//!   [`EgressRoute::MediaDownload`]) and retries retryable failures. A
//!   backend attaches its credentials only when the asset is on the
//!   provider's own origin ([`attach_auth`]), never to a CDN URL.

use std::future::Future;
use std::time::Duration;

use retry_policy::{Decision, ProcessRandomness, RetryPolicy};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::capability::{Adjustment, MediaCapability, MediaRequest};
use super::error::{codes, MediaError, PollTimeout};
use super::job::{Job, JobProgress, JobStatus, MediaOutput, WaitOptions};
use crate::egress::{normalize_base_url, url_origin, EgressPolicy, EgressRoute};

/// What one poll returned.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct PollUpdate {
    /// The job as it stands now.
    pub job: Job,
    /// A delay before the next poll the provider asked for (`Retry-After`),
    /// in milliseconds.
    pub retry_after_ms: Option<u64>,
}

impl PollUpdate {
    /// An update with no requested delay.
    pub fn new(job: Job) -> Self {
        Self {
            job,
            retry_after_ms: None,
        }
    }

    /// Sets the requested delay.
    #[must_use]
    pub fn with_retry_after_ms(mut self, ms: u64) -> Self {
        self.retry_after_ms = Some(ms);
        self
    }
}

/// A downloaded asset.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct Download {
    /// The bytes.
    pub bytes: Vec<u8>,
    /// Its media type, from the response or the output.
    pub mime: Option<String>,
}

impl Download {
    /// A download.
    pub fn new(bytes: Vec<u8>, mime: Option<String>) -> Self {
        Self { bytes, mime }
    }
}

/// A media provider's async job API: one call per method, no loops.
///
/// Implement it for a provider; [`MediaClient`] adds egress checks, snapping,
/// polling, retries and timeouts. [`FakeJobBackend`](super::FakeJobBackend)
/// is a scripted one for tests.
pub trait JobBackend: Send + Sync {
    /// The provider name, for [`Job::provider`] and errors.
    fn provider(&self) -> &str;

    /// The provider's API root, checked by the egress policy. `None` is
    /// denied by an allowlist policy.
    fn base_url(&self) -> Option<&str>;

    /// Starts a job. Called once per [`MediaClient::submit`], never retried.
    fn submit(
        &self,
        request: &MediaRequest,
    ) -> impl Future<Output = Result<Job, MediaError>> + Send;

    /// Reads the job's current state.
    fn poll(&self, job: &Job) -> impl Future<Output = Result<PollUpdate, MediaError>> + Send;

    /// Asks the provider to stop the job.
    fn cancel(&self, job: &Job) -> impl Future<Output = Result<Job, MediaError>> + Send;

    /// Fetches one finished asset. Attach credentials only when
    /// [`attach_auth`] says so.
    fn download(
        &self,
        output: &MediaOutput,
    ) -> impl Future<Output = Result<Download, MediaError>> + Send;
}

/// Whether a request to `url` may carry the provider's credentials: only
/// when it is on the same origin as the provider's API root. Asset URLs are
/// often signed CDN links on another host, and sending an API key there
/// leaks it.
///
/// ```
/// use cosmos_llm::media::attach_auth;
///
/// let base = Some("https://openrouter.ai/api/v1");
/// assert!(attach_auth("https://openrouter.ai/api/v1/videos/j/content", base));
/// assert!(!attach_auth("https://cdn.example.net/v.mp4?sig=x", base));
/// assert!(!attach_auth("https://openrouter.ai.evil.example/x", base));
/// assert!(!attach_auth("https://openrouter.ai/x", None));
/// ```
pub fn attach_auth(url: &str, provider_base_url: Option<&str>) -> bool {
    match (url_origin(url), provider_base_url.and_then(url_origin)) {
        (Some(a), Some(b)) => normalize_base_url(&a) == normalize_base_url(&b),
        _ => false,
    }
}

/// A submitted job and what snapping changed in the request.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct Submission {
    /// The job.
    pub job: Job,
    /// The request as sent.
    pub request: MediaRequest,
    /// What snapping changed. Show these to the user: they asked for
    /// something else.
    pub adjustments: Vec<Adjustment>,
}

/// Never wait less than this between polls, whatever a provider asks.
const MIN_POLL_DELAY: Duration = Duration::from_millis(100);

/// A poll that starts at the ceiling still gets this long to answer.
const MIN_POLL_WINDOW: Duration = Duration::from_secs(1);

/// Submits, waits for and downloads media jobs on a [`JobBackend`]. See the
/// [module docs](self).
#[derive(Debug, Clone)]
pub struct MediaClient<B> {
    backend: B,
    egress: EgressPolicy,
    retry: RetryPolicy,
}

impl<B: JobBackend> MediaClient<B> {
    /// A client over `backend`, with an allow-all egress policy and a retry
    /// policy of four attempts from a 2-second backoff for polls and
    /// downloads.
    pub fn new(backend: B) -> Self {
        Self {
            backend,
            egress: EgressPolicy::default(),
            retry: RetryPolicy::new()
                .max_attempts(4)
                .initial_backoff(Duration::from_secs(2)),
        }
    }

    /// Sets the egress policy.
    #[must_use]
    pub fn with_egress_policy(mut self, policy: EgressPolicy) -> Self {
        self.egress = policy;
        self
    }

    /// Sets the retry policy for polls and downloads. Submits are never
    /// retried.
    #[must_use]
    pub fn with_retry_policy(mut self, policy: RetryPolicy) -> Self {
        self.retry = policy;
        self
    }

    /// The backend.
    pub fn backend(&self) -> &B {
        &self.backend
    }

    fn check(
        &self,
        route: EgressRoute,
        base: Option<&str>,
        model: Option<&str>,
    ) -> Result<(), MediaError> {
        self.egress
            .check(route, base, model)
            .map_err(|d| MediaError::egress(&d))
    }

    /// Checks a poll. A poll URL on the provider's own origin is checked as
    /// the provider's API root; one elsewhere is checked by its own origin,
    /// so a provider cannot steer polling past the allowlist.
    fn check_poll(&self, job: &Job) -> Result<(), MediaError> {
        let base = self.backend.base_url();
        match job.poll_url.as_deref() {
            Some(url) if !attach_auth(url, base) => self.check(
                EgressRoute::Media,
                url_origin(url).as_deref(),
                Some(&job.model),
            ),
            _ => self.check(EgressRoute::Media, base, Some(&job.model)),
        }
    }

    /// Starts a job. With a `capability`, the request is snapped to it first
    /// and a capability for another kind of media is refused
    /// ([`codes::KIND_MISMATCH`]). Nothing is sent when the egress policy
    /// denies the request.
    ///
    /// # Errors
    ///
    /// The denial, the mismatch, or the backend's error.
    pub async fn submit(
        &self,
        request: &MediaRequest,
        capability: Option<&MediaCapability>,
    ) -> Result<Submission, MediaError> {
        self.check(
            EgressRoute::Media,
            self.backend.base_url(),
            Some(&request.model),
        )?;
        let (request, adjustments) = match capability {
            Some(cap) if cap.kind != request.kind => {
                return Err(MediaError::kind_mismatch(
                    &request.model,
                    request.kind,
                    cap.kind,
                ))
            }
            Some(cap) => {
                let snapped = request.snap(cap);
                (snapped.request, snapped.adjustments)
            }
            None => (request.clone(), Vec::new()),
        };
        let job = self.backend.submit(&request).await?;
        Ok(Submission {
            job,
            request,
            adjustments,
        })
    }

    /// Waits for `job` to finish. See [`MediaClient::wait_with_cancel`].
    ///
    /// # Errors
    ///
    /// As [`MediaClient::wait_with_cancel`].
    pub async fn wait<F>(
        &self,
        job: Job,
        options: &WaitOptions,
        on_progress: F,
    ) -> Result<Job, MediaError>
    where
        F: FnMut(&JobProgress) + Send,
    {
        self.wait_with_cancel(job, options, &CancellationToken::new(), on_progress)
            .await
    }

    /// Waits for `job` to finish, polling the backend, until it is done, it
    /// fails, the ceiling passes, or `cancel` fires. `on_progress` hears
    /// once before the first poll and after every poll.
    ///
    /// Cancelling stops the wait, not the job; call
    /// [`MediaClient::cancel`] for that.
    ///
    /// # Errors
    ///
    /// [`codes::POLL_TIMEOUT`] past the ceiling, [`codes::CANCELLED`] on
    /// `cancel`, the job's own error when it failed, [`codes::NO_OUTPUT`]
    /// when it finished with nothing, or a poll error that was not
    /// retryable or ran out of retries.
    pub async fn wait_with_cancel<F>(
        &self,
        mut job: Job,
        options: &WaitOptions,
        cancel: &CancellationToken,
        mut on_progress: F,
    ) -> Result<Job, MediaError>
    where
        F: FnMut(&JobProgress) + Send,
    {
        let start = Instant::now();
        let ceiling = Duration::from_millis(options.ceiling_ms);
        let interval = Duration::from_millis(options.poll_interval_ms).max(MIN_POLL_DELAY);
        on_progress(&JobProgress::of(&job, Duration::ZERO));
        if job.status.is_terminal() {
            return finish(job);
        }

        let mut rng = ProcessRandomness::new();
        let mut delay = interval;
        let mut failures = 0u32;
        let timeout = |job: &Job, start: Instant| {
            MediaError::poll_timeout(
                &job.id,
                PollTimeout {
                    elapsed_ms: u64::try_from(start.elapsed().as_millis()).unwrap_or(u64::MAX),
                    last_status: job.status,
                    ceiling_ms: options.ceiling_ms,
                    setting: options.setting.clone(),
                },
            )
        };

        loop {
            let elapsed = start.elapsed();
            if elapsed >= ceiling {
                return Err(timeout(&job, start));
            }
            tokio::select! {
                () = tokio::time::sleep(delay.min(ceiling - elapsed)) => {}
                () = cancel.cancelled() => return Err(MediaError::cancelled(&job.id)),
            }
            self.check_poll(&job)
                .map_err(|e| e.with_job(job.id.clone()))?;
            let window = ceiling.saturating_sub(start.elapsed()).max(MIN_POLL_WINDOW);
            let polled = tokio::select! {
                r = tokio::time::timeout(window, self.backend.poll(&job)) => r,
                () = cancel.cancelled() => return Err(MediaError::cancelled(&job.id)),
            };
            match polled {
                Err(_) => return Err(timeout(&job, start)),
                Ok(Ok(update)) => {
                    failures = 0;
                    job = update.job;
                    on_progress(&JobProgress::of(&job, start.elapsed()));
                    if job.status.is_terminal() {
                        return finish(job);
                    }
                    delay = update
                        .retry_after_ms
                        .map_or(interval, Duration::from_millis)
                        .max(MIN_POLL_DELAY);
                }
                Ok(Err(err)) => {
                    failures += 1;
                    match self.retry.decide(&err, failures, &mut rng) {
                        Decision::RetryAfter { delay: d, .. } => delay = d.max(MIN_POLL_DELAY),
                        _ => return Err(with_job(err, &job.id)),
                    }
                }
            }
        }
    }

    /// Asks the provider to stop `job`.
    ///
    /// # Errors
    ///
    /// An egress denial, or the backend's error ([`codes::UNSUPPORTED`] for
    /// a provider with no cancel call).
    pub async fn cancel(&self, job: &Job) -> Result<Job, MediaError> {
        self.check(
            EgressRoute::Media,
            self.backend.base_url(),
            Some(&job.model),
        )?;
        self.backend.cancel(job).await
    }

    /// Downloads one asset, retrying retryable failures.
    ///
    /// # Errors
    ///
    /// An egress denial for the asset's origin (nothing is sent), or the
    /// last download error.
    pub async fn download(&self, output: &MediaOutput) -> Result<Download, MediaError> {
        self.check(
            EgressRoute::MediaDownload,
            url_origin(&output.url).as_deref(),
            None,
        )?;
        let mut rng = ProcessRandomness::new();
        let mut attempt = 0u32;
        loop {
            attempt += 1;
            match self.backend.download(output).await {
                Ok(d) => return Ok(d),
                Err(err) => match self.retry.decide(&err, attempt, &mut rng) {
                    Decision::RetryAfter { delay, .. } => tokio::time::sleep(delay).await,
                    _ => return Err(err),
                },
            }
        }
    }

    /// Downloads every output of a finished job, in order.
    ///
    /// # Errors
    ///
    /// The first download that fails.
    pub async fn download_all(&self, job: &Job) -> Result<Vec<Download>, MediaError> {
        let mut out = Vec::with_capacity(job.outputs.len());
        for output in &job.outputs {
            out.push(self.download(output).await?);
        }
        Ok(out)
    }
}

fn with_job(err: MediaError, job_id: &str) -> MediaError {
    if err.job_id.is_some() {
        err
    } else {
        err.with_job(job_id)
    }
}

/// The result of a wait that reached a terminal status.
fn finish(job: Job) -> Result<Job, MediaError> {
    match job.status {
        JobStatus::Done if job.outputs.is_empty() => Err(MediaError::new(
            codes::NO_OUTPUT,
            format!("media job {} finished with nothing to download", job.id),
        )
        .with_job(job.id.clone())),
        JobStatus::Done => Ok(job),
        JobStatus::Cancelled => {
            let err = job.error.clone().unwrap_or_else(|| {
                MediaError::new(
                    codes::JOB_CANCELLED,
                    format!("media job {} was cancelled", job.id),
                )
                .with_retryable(false)
            });
            Err(with_job(err, &job.id))
        }
        _ => {
            let fallback = || {
                let what = if job.status == JobStatus::Interrupted {
                    codes::INTERRUPTED
                } else {
                    codes::JOB_FAILED
                };
                MediaError::new(
                    what,
                    format!("media job {} {}", job.id, job.status.as_str()),
                )
            };
            Err(with_job(
                job.error.clone().unwrap_or_else(fallback),
                &job.id,
            ))
        }
    }
}
