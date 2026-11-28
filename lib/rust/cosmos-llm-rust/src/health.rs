//! Model health: which models are sidelined right now, and why.
//!
//! [`ModelInfo`](crate::ModelInfo) holds static facts about a model.
//! [`ModelHealth`] holds the dynamic one: a model that recently broke its
//! output protocol, or kept failing at its provider, is marked degraded for a
//! while, and fallback routing skips it until the mark expires.
//!
//! - Marks are [`HealthMark`]s: model, reason, [`HealthSource`], and when
//!   it was marked and expires, in Unix milliseconds. A mark is data, so a
//!   host can persist [`ModelHealth::marks`] and [`ModelHealth::load`] them
//!   back.
//! - A mark past its expiry is gone on the next read, with no sweeper.
//! - The clock is injectable ([`ModelHealth::with_clock`]), so expiry is
//!   testable without sleeping.
//! - Writers are conformance runs (`Conformance` in `cosmos-llm-predict`),
//!   failure classes ([`ModelHealth::mark_failure`], for the categories
//!   [`implicates_model`] accepts), and people ([`HealthSource::Manual`]).
//!
//! ```
//! use std::sync::Arc;
//! use std::sync::atomic::{AtomicU64, Ordering};
//! use std::time::Duration;
//! use cosmos_llm::health::{HealthSource, ModelHealth};
//!
//! let now = Arc::new(AtomicU64::new(1_000));
//! let clock = now.clone();
//! let health = ModelHealth::new().with_clock(move || clock.load(Ordering::SeqCst));
//!
//! health.mark("model-a", HealthSource::Conformance, "warning", "", Duration::from_secs(60));
//! assert_eq!(health.first_healthy(&["model-a", "model-b"]), Some("model-b"));
//!
//! now.store(61_000, Ordering::SeqCst);
//! assert_eq!(health.first_healthy(&["model-a", "model-b"]), Some("model-a"));
//! ```

use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::failure::FailureCategory;

/// How long a mark lasts unless the writer says otherwise: 24 hours.
pub const DEFAULT_HEALTH_TTL: Duration = Duration::from_secs(24 * 60 * 60);

/// Who marked a model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum HealthSource {
    /// A conformance run found the model not following a protocol.
    Conformance,
    /// A classified request failure.
    Failure,
    /// A person.
    Manual,
}

/// One model marked degraded.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct HealthMark {
    /// The model id, as routing names it.
    pub model: String,
    /// Why, as a `snake_case` reason (`warning`, `server`, ...).
    pub reason: String,
    /// Who marked it.
    pub source: HealthSource,
    /// More about the reason, if the writer had it.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub detail: String,
    /// When it was marked, in Unix milliseconds.
    pub marked_at_ms: u64,
    /// When it expires, in Unix milliseconds. Reads at or after this see no
    /// mark.
    pub expires_at_ms: u64,
}

/// A clock returning Unix milliseconds.
pub type Clock = dyn Fn() -> u64 + Send + Sync;

fn system_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// An in-memory map of degraded models, with a TTL per mark.
///
/// Shareable: methods take `&self`, so wrap it in an `Arc` and hand it to
/// every writer and router. A new mark for a model replaces the old one.
pub struct ModelHealth {
    marks: Mutex<BTreeMap<String, HealthMark>>,
    clock: Arc<Clock>,
}

impl fmt::Debug for ModelHealth {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ModelHealth")
            .field("marks", &self.lock().len())
            .finish()
    }
}

impl Default for ModelHealth {
    fn default() -> Self {
        Self::new()
    }
}

impl ModelHealth {
    /// An empty registry on the system clock.
    pub fn new() -> Self {
        Self {
            marks: Mutex::new(BTreeMap::new()),
            clock: Arc::new(system_ms),
        }
    }

    /// Uses `clock`, which returns Unix milliseconds, instead of the system
    /// clock.
    #[must_use]
    pub fn with_clock(mut self, clock: impl Fn() -> u64 + Send + Sync + 'static) -> Self {
        self.clock = Arc::new(clock);
        self
    }

    fn lock(&self) -> MutexGuard<'_, BTreeMap<String, HealthMark>> {
        self.marks.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn now(&self) -> u64 {
        (self.clock)()
    }

    /// Marks `model` degraded for `ttl` from now, replacing any mark it had.
    /// A zero `ttl` writes a mark that is already expired.
    pub fn mark(
        &self,
        model: &str,
        source: HealthSource,
        reason: &str,
        detail: &str,
        ttl: Duration,
    ) -> HealthMark {
        let now = self.now();
        let ttl_ms = u64::try_from(ttl.as_millis()).unwrap_or(u64::MAX);
        let mark = HealthMark {
            model: model.to_owned(),
            reason: reason.to_owned(),
            source,
            detail: detail.to_owned(),
            marked_at_ms: now,
            expires_at_ms: now.saturating_add(ttl_ms),
        };
        self.lock().insert(model.to_owned(), mark.clone());
        mark
    }

    /// Marks `model` after a request failure classified as `category`, if
    /// [`implicates_model`] says the category is about the model or its
    /// provider. Returns the mark, or `None` when nothing was written.
    pub fn mark_failure(
        &self,
        model: &str,
        category: FailureCategory,
        ttl: Duration,
    ) -> Option<HealthMark> {
        implicates_model(category)
            .then(|| self.mark(model, HealthSource::Failure, category.as_str(), "", ttl))
    }

    /// The live mark for `model`. An expired mark is removed and `None`
    /// returned.
    pub fn get(&self, model: &str) -> Option<HealthMark> {
        let now = self.now();
        let mut marks = self.lock();
        match marks.get(model) {
            Some(mark) if now >= mark.expires_at_ms => {
                marks.remove(model);
                None
            }
            other => other.cloned(),
        }
    }

    /// Whether `model` has a live mark.
    pub fn is_degraded(&self, model: &str) -> bool {
        self.get(model).is_some()
    }

    /// Removes `model`'s mark. Returns whether there was a live one.
    pub fn clear(&self, model: &str) -> bool {
        let now = self.now();
        self.lock()
            .remove(model)
            .is_some_and(|m| now < m.expires_at_ms)
    }

    /// Every live mark, by model id. Expired marks are removed.
    pub fn marks(&self) -> Vec<HealthMark> {
        let now = self.now();
        let mut marks = self.lock();
        marks.retain(|_, m| now < m.expires_at_ms);
        marks.values().cloned().collect()
    }

    /// Adds saved marks, keeping only those still live. A loaded mark
    /// replaces one for the same model.
    pub fn load(&self, saved: impl IntoIterator<Item = HealthMark>) {
        let now = self.now();
        let mut marks = self.lock();
        for mark in saved {
            if now < mark.expires_at_ms {
                marks.insert(mark.model.clone(), mark);
            }
        }
    }

    /// `candidates` without the degraded ones, in order.
    pub fn healthy<'a, S: AsRef<str>>(&self, candidates: &'a [S]) -> Vec<&'a str> {
        candidates
            .iter()
            .map(AsRef::as_ref)
            .filter(|m| !self.is_degraded(m))
            .collect()
    }

    /// The first candidate with no live mark: what fallback routing picks.
    pub fn first_healthy<'a, S: AsRef<str>>(&self, candidates: &'a [S]) -> Option<&'a str> {
        candidates
            .iter()
            .map(AsRef::as_ref)
            .find(|m| !self.is_degraded(m))
    }
}

/// Whether a failure of `category` says the model, or the provider serving
/// it, is unhealthy: `model_not_found`, `server`, `rate_limit`, `timeout`,
/// `network`, `empty_output`, `invalid_response` and `streaming`.
///
/// The rest are about the request (`context_length`, `invalid_request`,
/// `content_filtered`), the account (`authentication`,
/// `insufficient_quota`), the caller (`cancelled`, `aborted`,
/// `limit_reached`, `configuration`), a tool, or nothing known, and would
/// fail the same way on the next model too.
pub fn implicates_model(category: FailureCategory) -> bool {
    matches!(
        category,
        FailureCategory::ModelNotFound
            | FailureCategory::Server
            | FailureCategory::RateLimit
            | FailureCategory::Timeout
            | FailureCategory::Network
            | FailureCategory::EmptyOutput
            | FailureCategory::InvalidResponse
            | FailureCategory::Streaming
    )
}
