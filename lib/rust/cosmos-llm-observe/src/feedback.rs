//! User feedback as a score: exported like any trace event, and kept as a
//! label for eval records.

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::export::{event_id, ExportBatch, ObservationKind, TraceEvent};
use crate::redactor::Redactor;

/// The default score name.
pub const USER_RATING: &str = "user_rating";

/// A score for a run: usually a user's thumbs up (`+1`) or down (`-1`) and
/// why.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::{Feedback, Redactor, Verdict};
///
/// let f = Feedback::thumbs("run-7", false, Some("edited the wrong file, see bob@example.com".into()));
/// let batch = f.to_batch(&Redactor::builtin());
/// let e = &batch.events()[0];
/// assert_eq!(e.event_type, "score");
/// assert_eq!(e.body["value"], -1.0);
/// assert_eq!(e.body["reason"], "edited the wrong file, see [REDACTED:email]");
/// assert_eq!(f.label().verdict, Verdict::Negative);
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Feedback {
    /// The run being scored.
    pub run_id: String,
    /// The score's name; one value per name per run.
    pub name: String,
    /// The score.
    pub value: f64,
    /// Why, in the user's words.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// When it was given, in Unix milliseconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_ms: Option<u64>,
}

/// Which way a score points.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Verdict {
    /// Above zero.
    Positive,
    /// Zero.
    Neutral,
    /// Below zero.
    Negative,
}

/// Feedback as a label on a run, for building eval records (`-1114`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct FeedbackLabel {
    /// The run.
    pub run_id: String,
    /// The score's name.
    pub name: String,
    /// Which way it points.
    pub verdict: Verdict,
    /// The score.
    pub value: f64,
    /// Why, unredacted: a label stays in-process. Redact before writing it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl Feedback {
    /// A score named [`USER_RATING`].
    pub fn new(run_id: impl Into<String>, value: f64, reason: Option<String>) -> Self {
        Self {
            run_id: run_id.into(),
            name: USER_RATING.to_owned(),
            value,
            reason,
            timestamp_ms: None,
        }
    }

    /// `+1` for up, `-1` for down.
    pub fn thumbs(run_id: impl Into<String>, up: bool, reason: Option<String>) -> Self {
        Self::new(run_id, if up { 1.0 } else { -1.0 }, reason)
    }

    /// Renames the score.
    #[must_use]
    pub fn named(mut self, name: impl Into<String>) -> Self {
        self.name = name.into();
        self
    }

    /// Sets when it was given.
    #[must_use]
    pub fn at(mut self, timestamp_ms: u64) -> Self {
        self.timestamp_ms = Some(timestamp_ms);
        self
    }

    /// Which way it points.
    pub fn verdict(&self) -> Verdict {
        if self.value > 0.0 {
            Verdict::Positive
        } else if self.value < 0.0 {
            Verdict::Negative
        } else {
            Verdict::Neutral
        }
    }

    /// The stable id: purpose `score`, body `{run_id}/{name}`, so scoring a
    /// run again replaces the earlier score in a store keyed by id.
    pub fn id(&self) -> String {
        event_id("score", "score", &format!("{}/{}", self.run_id, self.name))
    }

    /// The score as a one-event batch, with the reason masked.
    pub fn to_batch(&self, redactor: &Redactor) -> ExportBatch {
        let reason = self.reason.as_deref().map(|r| redactor.mask(r).0);
        let mut event = TraceEvent::new(
            self.run_id.clone(),
            0,
            ObservationKind::TaskRun,
            self.run_id.clone(),
            "score",
            json!({"name": self.name, "value": self.value, "reason": reason}),
        )
        .at(self.timestamp_ms);
        event.id = self.id();
        ExportBatch::redacted(vec![event])
    }

    /// The label for eval records.
    pub fn label(&self) -> FeedbackLabel {
        FeedbackLabel {
            run_id: self.run_id.clone(),
            name: self.name.clone(),
            verdict: self.verdict(),
            value: self.value,
            reason: self.reason.clone(),
        }
    }
}
