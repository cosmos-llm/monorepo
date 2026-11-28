//! Media generation: capability snapping, async jobs, failures with next
//! steps, and prompt templates (`lib/TODO/-1137`).
//!
//! The data half is always compiled, because [`ModelInfo`](crate::ModelInfo)
//! carries a [`MediaCapability`] and an IR has one serde shape whatever
//! features are on:
//!
//! - [`capability`]: [`MediaCapability`], [`MediaRequest`], and the pure
//!   [`MediaRequest::snap`] that clamps a request to what a model accepts
//!   and reports each [`Adjustment`].
//! - [`job`]: [`Job`], [`JobStatus`], [`JobProgress`], [`WaitOptions`], and
//!   [`interrupt_in_flight`] for jobs reloaded after a restart.
//! - [`error`]: [`MediaError`] with a [`Subject`], an optional `retryable`
//!   and an optional [`NextStep`], where `None` means "not proven".
//! - [`template`]: [`PromptTemplate`] with inline slots and license
//!   attribution.
//!
//! The `media` feature adds the runtime: the [`JobBackend`] trait, the
//! [`MediaClient`] that submits, polls (following `Retry-After`, up to a
//! ceiling) and downloads (sending credentials only to the provider's own
//! origin), and the network-free [`FakeJobBackend`]. The `media-openrouter`
//! feature adds `OpenRouterVideoBackend`, a real backend for OpenRouter's
//! video API.
//!
//! ```
//! # #[cfg(feature = "media")]
//! # tokio_test::block_on(async {
//! use cosmos_llm::media::{
//!     FakeJobBackend, FakeStep, MediaCapability, MediaClient, MediaKind, MediaOutput,
//!     MediaRequest, WaitOptions,
//! };
//!
//! let fake = FakeJobBackend::new("fake", "https://media.fake/v1")
//!     .then(FakeStep::Done(vec![MediaOutput::new("https://cdn.fake/clip.mp4")]))
//!     .with_asset("https://cdn.fake/clip.mp4", b"mp4 bytes".to_vec());
//! let client = MediaClient::new(fake);
//!
//! let cap = MediaCapability::new(MediaKind::Video).with_durations([5, 10]);
//! let request = MediaRequest::new("wan-2.5", MediaKind::Video, "A heron lands on a pier")
//!     .with_duration(7);
//! let submitted = client.submit(&request, Some(&cap)).await.unwrap();
//! assert_eq!(submitted.request.duration_s, Some(5));
//!
//! let options = WaitOptions::new().poll_interval(std::time::Duration::from_millis(100));
//! let job = client.wait(submitted.job, &options, |p| println!("{}", p.line)).await.unwrap();
//! let files = client.download_all(&job).await.unwrap();
//! assert_eq!(files[0].bytes, b"mp4 bytes");
//! // The CDN never saw the provider's credentials.
//! assert!(!client.backend().downloads()[0].authorized);
//! # });
//! ```

pub mod capability;
pub mod error;
pub mod job;
pub mod template;

#[cfg(feature = "media")]
mod fake;
#[cfg(feature = "media-openrouter")]
mod openrouter;
#[cfg(feature = "media")]
pub mod runner;

pub use capability::{
    snap_duration, Adjustment, AdjustmentReason, FrameImage, MediaCapability, MediaKind,
    MediaRequest, Snapped,
};
pub use error::{codes, next_step_for, MediaError, NextStep, PollTimeout, Subject};
pub use job::{
    interrupt_in_flight, now_unix_ms, Job, JobProgress, JobStatus, MediaOutput, WaitOptions,
    DEFAULT_CEILING_SETTING, DEFAULT_POLL_CEILING_MS, DEFAULT_POLL_INTERVAL_MS,
};
pub use template::{
    load_dir, PromptTemplate, Rejected, Slot, TemplateError, TemplateScan, TemplateSource,
    MIN_PROMPT_CHARS,
};

#[cfg(feature = "media")]
pub use fake::{DownloadRecord, FakeJobBackend, FakeStep};
#[cfg(feature = "media-openrouter")]
pub use openrouter::OpenRouterVideoBackend;
#[cfg(feature = "media")]
pub use runner::{attach_auth, Download, JobBackend, MediaClient, PollUpdate, Submission};
