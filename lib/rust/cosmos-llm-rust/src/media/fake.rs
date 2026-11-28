//! [`FakeJobBackend`]: a scripted [`JobBackend`] with no network, for tests.

use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, MutexGuard};

use super::capability::MediaRequest;
use super::error::MediaError;
use super::job::{Job, JobStatus, MediaOutput};
use super::runner::{attach_auth, Download, JobBackend, PollUpdate};

/// What the next poll of a [`FakeJobBackend`] returns.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum FakeStep {
    /// The job is at `status`, optionally with progress and a requested
    /// delay before the next poll.
    Status {
        /// The status.
        status: JobStatus,
        /// Fraction done.
        progress: Option<f64>,
        /// `Retry-After`, in milliseconds.
        retry_after_ms: Option<u64>,
    },
    /// The job finished with these outputs.
    Done(Vec<MediaOutput>),
    /// The job failed with this error.
    Failed(MediaError),
    /// The poll call itself failed.
    Error(MediaError),
    /// The poll never answers.
    Hang,
}

impl FakeStep {
    /// The job is running.
    pub fn running() -> Self {
        Self::Status {
            status: JobStatus::Running,
            progress: None,
            retry_after_ms: None,
        }
    }

    /// The job is running, this far along.
    pub fn progress(fraction: f64) -> Self {
        Self::Status {
            status: JobStatus::Running,
            progress: Some(fraction),
            retry_after_ms: None,
        }
    }

    /// The job is running and the provider asks to wait `ms` before the
    /// next poll.
    pub fn retry_after(ms: u64) -> Self {
        Self::Status {
            status: JobStatus::Running,
            progress: None,
            retry_after_ms: Some(ms),
        }
    }
}

/// One download a [`FakeJobBackend`] served.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct DownloadRecord {
    /// The URL asked for.
    pub url: String,
    /// Whether credentials would have been sent ([`attach_auth`]).
    pub authorized: bool,
}

#[derive(Debug, Default)]
struct State {
    script: VecDeque<FakeStep>,
    submit_error: Option<MediaError>,
    submits: Vec<MediaRequest>,
    polls: u32,
    cancels: u32,
    downloads: Vec<DownloadRecord>,
    assets: HashMap<String, Vec<u8>>,
    next_id: u32,
}

/// A [`JobBackend`] that plays a script of poll results and records every
/// call. Once the script runs out, every poll says the job is running.
///
/// ```
/// use cosmos_llm::media::{FakeJobBackend, FakeStep, MediaOutput};
///
/// let fake = FakeJobBackend::new("fake", "https://media.fake/v1")
///     .then(FakeStep::progress(0.5))
///     .then(FakeStep::Done(vec![MediaOutput::new("https://cdn.fake/a.mp4")]))
///     .with_asset("https://cdn.fake/a.mp4", b"mp4".to_vec());
/// assert_eq!(fake.polls(), 0);
/// ```
#[derive(Debug)]
pub struct FakeJobBackend {
    provider: String,
    base_url: Option<String>,
    created_at_ms: u64,
    state: Mutex<State>,
}

impl FakeJobBackend {
    /// A fake for `provider` at `base_url`.
    pub fn new(provider: impl Into<String>, base_url: impl Into<String>) -> Self {
        Self {
            provider: provider.into(),
            base_url: Some(base_url.into()),
            created_at_ms: 0,
            state: Mutex::new(State::default()),
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Appends a poll result to the script.
    #[must_use]
    pub fn then(self, step: FakeStep) -> Self {
        self.state().script.push_back(step);
        self
    }

    /// Makes `submit` fail with `error`.
    #[must_use]
    pub fn failing_submit(self, error: MediaError) -> Self {
        self.state().submit_error = Some(error);
        self
    }

    /// Serves `bytes` for downloads of `url`. Other URLs answer 404.
    #[must_use]
    pub fn with_asset(self, url: impl Into<String>, bytes: Vec<u8>) -> Self {
        self.state().assets.insert(url.into(), bytes);
        self
    }

    /// Every request submitted, in order.
    pub fn submits(&self) -> Vec<MediaRequest> {
        self.state().submits.clone()
    }

    /// How many polls were made.
    pub fn polls(&self) -> u32 {
        self.state().polls
    }

    /// How many cancels were made.
    pub fn cancels(&self) -> u32 {
        self.state().cancels
    }

    /// Every download, in order.
    pub fn downloads(&self) -> Vec<DownloadRecord> {
        self.state().downloads.clone()
    }
}

impl JobBackend for FakeJobBackend {
    fn provider(&self) -> &str {
        &self.provider
    }

    fn base_url(&self) -> Option<&str> {
        self.base_url.as_deref()
    }

    async fn submit(&self, request: &MediaRequest) -> Result<Job, MediaError> {
        let mut state = self.state();
        state.submits.push(request.clone());
        if let Some(err) = state.submit_error.clone() {
            return Err(err);
        }
        state.next_id += 1;
        let id = format!("job-{}", state.next_id);
        let poll_url = format!("{}/jobs/{id}", self.base_url.as_deref().unwrap_or("fake:"));
        Ok(Job::new(id, &self.provider, &request.model, request.kind)
            .with_poll_url(poll_url)
            .with_created_at_ms(self.created_at_ms))
    }

    async fn poll(&self, job: &Job) -> Result<PollUpdate, MediaError> {
        let step = {
            let mut state = self.state();
            state.polls += 1;
            state.script.pop_front().unwrap_or_else(FakeStep::running)
        };
        let mut job = job.clone();
        let mut retry_after = None;
        match step {
            FakeStep::Status {
                status,
                progress,
                retry_after_ms,
            } => {
                job.status = status;
                job.progress = progress.or(job.progress);
                retry_after = retry_after_ms;
            }
            FakeStep::Done(outputs) => {
                job.status = JobStatus::Done;
                job.progress = Some(1.0);
                job.outputs = outputs;
            }
            FakeStep::Failed(err) => {
                job.status = JobStatus::Failed;
                job.error = Some(err);
            }
            FakeStep::Error(err) => return Err(err),
            FakeStep::Hang => std::future::pending::<()>().await,
        }
        job.provider_status = Some(job.status.as_str().to_owned());
        let update = PollUpdate::new(job);
        Ok(match retry_after {
            Some(ms) => update.with_retry_after_ms(ms),
            None => update,
        })
    }

    async fn cancel(&self, job: &Job) -> Result<Job, MediaError> {
        self.state().cancels += 1;
        Ok(job.clone().with_status(JobStatus::Cancelled))
    }

    async fn download(&self, output: &MediaOutput) -> Result<Download, MediaError> {
        let mut state = self.state();
        state.downloads.push(DownloadRecord {
            url: output.url.clone(),
            authorized: attach_auth(&output.url, self.base_url.as_deref()),
        });
        match state.assets.get(&output.url) {
            Some(bytes) => Ok(Download::new(bytes.clone(), output.mime.clone())),
            None => Err(MediaError::from_status("download", 404, "not found", None)),
        }
    }
}
