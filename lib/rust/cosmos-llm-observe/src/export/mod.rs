//! Trace export: redacted batches, stable event ids, and exporters that
//! report what they delivered instead of failing the run.
//!
//! The pipeline is IR → IR:
//!
//! 1. A run's events are turned into [`TraceEvent`]s and **redacted** on the
//!    way into an [`ExportBatch`]. A batch can only be built through a
//!    redacting constructor: [`trace::TraceBuilder`](crate::trace::TraceBuilder)
//!    (feature `agent`, through [`EventRedactor`](crate::events::EventRedactor)),
//!    [`Feedback::to_batch`](crate::Feedback::to_batch), or
//!    [`ExportBatch::masked`] for anything else. It deliberately has no
//!    `Deserialize`, so nothing unredacted can be passed off as one.
//! 2. An [`Exporter`] writes or sends the batch and returns one [`Delivery`]
//!    per event: delivered, or dropped with a typed [`DropReason`]. It never
//!    returns an error into the run and never panics on I/O.
//!
//! Event ids are a hash of a fixed recipe ([`event_id`]), so exporting the
//! same run twice produces the same ids and a store that deduplicates on id
//! keeps one copy. Exporters here also skip ids they already delivered
//! ([`DeliveryState`]).
//!
//! Shipped exporters: [`JsonlExporter`] (a local file or any writer) and
//! [`MemoryExporter`] (for tests and in-process consumers). [`Shadow`] runs a
//! migration between two mappings without double-writing. [`langfuse`] holds
//! the network-free half of a Langfuse exporter (payload mapping, 207
//! handling, retry rules) behind an [`HttpTransport`](langfuse::HttpTransport)
//! trait; no HTTP client is bundled. An OTLP exporter is not provided yet; it
//! would implement [`Exporter`] the same way.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

use crate::payload::mask_value;
use crate::redactor::{RedactionCounts, Redactor};

pub mod jsonl;
pub mod langfuse;
pub mod memory;
pub mod shadow;

pub use jsonl::JsonlExporter;
pub use memory::MemoryExporter;
pub use shadow::{DiffEntry, Shadow, ShadowMode, ShadowOutcome};

/// The version of the trace event shape, written in each JSONL header.
pub const TRACE_V: u32 = 1;

/// The schema name in a trace JSONL header.
pub const TRACE_SCHEMA: &str = "cosmos-llm-trace";

/// The prefix of the event-id recipe. Changing it changes every id.
pub const EVENT_ID_RECIPE: &str = "cosmos-llm-observe/event/v1";

/// The stable id of an exported event:
/// `sha256("cosmos-llm-observe/event/v1\n{purpose}\n{event_type}\n{body_id}")`,
/// as lowercase hex.
///
/// `purpose` separates families (`trace`, `score`); `body_id` names the
/// thing within the run (`{run_id}/{seq}` for a trace event).
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::export::event_id;
///
/// let a = event_id("trace", "text_delta", "run-1/3");
/// assert_eq!(a, event_id("trace", "text_delta", "run-1/3"));
/// assert_ne!(a, event_id("trace", "text_delta", "run-1/4"));
/// assert_eq!(a.len(), 64);
/// ```
pub fn event_id(purpose: &str, event_type: &str, body_id: &str) -> String {
    let mut h = Sha256::new();
    h.update(format!("{EVENT_ID_RECIPE}\n{purpose}\n{event_type}\n{body_id}").as_bytes());
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

/// What an exported event is about.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ObservationKind {
    /// The run as a whole: errors, retries, timelines, feedback scores.
    TaskRun,
    /// A subagent's run inside this one.
    ChildAgent,
    /// One model call (a turn): deltas and usage.
    ModelCall,
    /// One tool call.
    Tool,
}

/// One exported event: an id, where it belongs, and its redacted body.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct TraceEvent {
    /// The stable id from [`event_id`].
    pub id: String,
    /// The run it belongs to.
    pub run_id: String,
    /// Its position in the run, from 0. Zero for scores.
    pub seq: u64,
    /// What it is about.
    pub kind: ObservationKind,
    /// The observation it belongs to, e.g. `{run_id}/1/turn/2` or
    /// `{run_id}/tool/{call_id}`.
    pub observation_id: String,
    /// The event's type, e.g. `text_delta` or `score`.
    pub event_type: String,
    /// When it happened, in Unix milliseconds, if known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_ms: Option<u64>,
    /// The redacted event.
    pub body: Value,
}

impl TraceEvent {
    /// A trace event with its id derived from the recipe, purpose `trace`.
    pub fn new(
        run_id: impl Into<String>,
        seq: u64,
        kind: ObservationKind,
        observation_id: impl Into<String>,
        event_type: impl Into<String>,
        body: Value,
    ) -> Self {
        let run_id = run_id.into();
        let event_type = event_type.into();
        Self {
            id: event_id("trace", &event_type, &format!("{run_id}/{seq}")),
            run_id,
            seq,
            kind,
            observation_id: observation_id.into(),
            event_type,
            timestamp_ms: None,
            body,
        }
    }

    /// Sets the timestamp.
    #[must_use]
    pub fn at(mut self, timestamp_ms: Option<u64>) -> Self {
        self.timestamp_ms = timestamp_ms;
        self
    }
}

/// Redacted events, ready for an [`Exporter`]. See the [module docs](self)
/// for how one is built.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct ExportBatch {
    events: Vec<TraceEvent>,
}

impl ExportBatch {
    /// Wraps events that have already been through a redactor.
    pub(crate) fn redacted(events: Vec<TraceEvent>) -> Self {
        Self { events }
    }

    /// Builds a batch from events of any origin by masking every string in
    /// each body (secrets, PII and home paths). Ids, run ids and types are
    /// kept. Returns the counts of what was masked.
    ///
    /// Use this for events that did not come from an
    /// [`EventRedactor`](crate::events::EventRedactor). It knows no tool
    /// policy, so it masks rather than drops.
    pub fn masked(redactor: &Redactor, events: Vec<TraceEvent>) -> (Self, RedactionCounts) {
        let mut counts = RedactionCounts::new();
        let events = events
            .into_iter()
            .map(|mut e| {
                e.body = mask_value(redactor, &e.body, &mut counts);
                e
            })
            .collect();
        (Self { events }, counts)
    }

    /// The events, in order.
    pub fn events(&self) -> &[TraceEvent] {
        &self.events
    }

    /// The events' ids, in order.
    pub fn ids(&self) -> Vec<String> {
        self.events.iter().map(|e| e.id.clone()).collect()
    }

    /// Whether the batch is empty.
    pub fn is_empty(&self) -> bool {
        self.events.is_empty()
    }

    /// How many events it holds.
    pub fn len(&self) -> usize {
        self.events.len()
    }

    /// Appends another batch.
    pub fn extend(&mut self, other: ExportBatch) {
        self.events.extend(other.events);
    }

    /// The subset whose ids satisfy `keep`, still redacted.
    pub fn filter(&self, mut keep: impl FnMut(&TraceEvent) -> bool) -> ExportBatch {
        Self {
            events: self.events.iter().filter(|e| keep(e)).cloned().collect(),
        }
    }
}

/// Why an event was not delivered.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum DropReason {
    /// Writing failed.
    Io {
        /// The error.
        message: String,
    },
    /// The event could not be encoded.
    Encode {
        /// The error.
        message: String,
    },
    /// The receiver refused it (a 4xx, or a per-event error in a 207).
    Rejected {
        /// The HTTP status, when there is one.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        status: Option<u16>,
        /// What the receiver said.
        message: String,
    },
    /// Every attempt hit a retryable failure (429 or 5xx).
    RetriesExhausted {
        /// The last status.
        status: u16,
        /// How many attempts were made.
        attempts: u32,
    },
    /// The request never got a response.
    Transport {
        /// The error.
        message: String,
    },
}

/// What happened to one event.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Delivery {
    /// It reached the destination (now or on an earlier export).
    Delivered {
        /// The event id.
        id: String,
    },
    /// It did not, and why.
    Dropped {
        /// The event id.
        id: String,
        /// Why.
        reason: DropReason,
    },
}

impl Delivery {
    /// The event id.
    pub fn id(&self) -> &str {
        match self {
            Delivery::Delivered { id } | Delivery::Dropped { id, .. } => id,
        }
    }

    /// Whether it was delivered.
    pub fn is_delivered(&self) -> bool {
        matches!(self, Delivery::Delivered { .. })
    }
}

/// Where an event's delivery stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum DeliveryStatus {
    /// Tried and not yet delivered.
    Pending,
    /// Delivered.
    Delivered,
    /// Given up on.
    Dropped,
}

/// One event's delivery record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DeliveryRecord {
    /// The key the receiver deduplicates on: the event id.
    pub idempotency_key: String,
    /// Where it stands.
    pub status: DeliveryStatus,
    /// Attempts so far.
    pub attempts: u32,
}

/// Per-exporter delivery records, keyed by event id. Data only, so it can be
/// persisted and reloaded to resume without re-sending.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DeliveryState {
    /// The records.
    #[serde(default)]
    pub records: BTreeMap<String, DeliveryRecord>,
}

impl DeliveryState {
    /// An empty state.
    pub fn new() -> Self {
        Self::default()
    }

    /// Whether `id` was already delivered.
    pub fn delivered(&self, id: &str) -> bool {
        self.records
            .get(id)
            .is_some_and(|r| r.status == DeliveryStatus::Delivered)
    }

    /// Counts an attempt for `id`.
    pub fn attempt(&mut self, id: &str) {
        let r = self
            .records
            .entry(id.to_owned())
            .or_insert_with(|| DeliveryRecord {
                idempotency_key: id.to_owned(),
                status: DeliveryStatus::Pending,
                attempts: 0,
            });
        r.attempts += 1;
    }

    /// Records the outcome of `delivery`.
    pub fn settle(&mut self, delivery: &Delivery) {
        let status = if delivery.is_delivered() {
            DeliveryStatus::Delivered
        } else {
            DeliveryStatus::Dropped
        };
        let id = delivery.id();
        let r = self
            .records
            .entry(id.to_owned())
            .or_insert_with(|| DeliveryRecord {
                idempotency_key: id.to_owned(),
                status,
                attempts: 0,
            });
        r.status = status;
    }

    /// Splits `batch` into what still needs sending and `Delivered` reports
    /// for the ids already delivered.
    pub fn pending(&self, batch: &ExportBatch) -> (ExportBatch, Vec<Delivery>) {
        let done = batch
            .events()
            .iter()
            .filter(|e| self.delivered(&e.id))
            .map(|e| Delivery::Delivered { id: e.id.clone() })
            .collect();
        (batch.filter(|e| !self.delivered(&e.id)), done)
    }
}

/// Puts deliveries back in batch order.
pub(crate) fn in_order(batch: &ExportBatch, mut deliveries: Vec<Delivery>) -> Vec<Delivery> {
    let pos: BTreeMap<&str, usize> = batch
        .events()
        .iter()
        .enumerate()
        .map(|(i, e)| (e.id.as_str(), i))
        .collect();
    deliveries.sort_by_key(|d| pos.get(d.id()).copied().unwrap_or(usize::MAX));
    deliveries
}

/// A destination for trace events.
///
/// `export` must not panic and must not fail the run: every problem is a
/// [`Delivery::Dropped`] for the events it affected. `render` builds the
/// payload the exporter would write or send, without I/O, so [`Shadow`] can
/// compare two mappings.
pub trait Exporter: Send {
    /// A short name for reports.
    fn name(&self) -> &str;

    /// The payload for `batch`, built locally.
    ///
    /// # Errors
    ///
    /// When the batch cannot be encoded.
    fn render(&self, batch: &ExportBatch) -> Result<Value, String>;

    /// Writes or sends `batch`; one [`Delivery`] per event, in batch order.
    fn export(&mut self, batch: &ExportBatch) -> Vec<Delivery>;
}

impl<E: Exporter + ?Sized> Exporter for Box<E> {
    fn name(&self) -> &str {
        (**self).name()
    }
    fn render(&self, batch: &ExportBatch) -> Result<Value, String> {
        (**self).render(batch)
    }
    fn export(&mut self, batch: &ExportBatch) -> Vec<Delivery> {
        (**self).export(batch)
    }
}

/// Several exporters fed the same batches.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::export::{ExportHub, MemoryExporter};
/// use cosmos_llm_observe::{Feedback, Redactor};
///
/// let memory = MemoryExporter::new();
/// let mut hub = ExportHub::new().with(memory.clone());
/// let report = hub.record_feedback(&Feedback::thumbs("run-1", true, None), &Redactor::builtin());
/// assert!(report[0].1[0].is_delivered());
/// assert_eq!(memory.events()[0].event_type, "score");
/// ```
#[derive(Default)]
pub struct ExportHub {
    exporters: Vec<Box<dyn Exporter>>,
}

impl std::fmt::Debug for ExportHub {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let names: Vec<&str> = self.exporters.iter().map(|e| e.name()).collect();
        f.debug_struct("ExportHub")
            .field("exporters", &names)
            .finish()
    }
}

impl ExportHub {
    /// A hub with no exporters.
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds an exporter.
    #[must_use]
    pub fn with(mut self, exporter: impl Exporter + 'static) -> Self {
        self.exporters.push(Box::new(exporter));
        self
    }

    /// Sends `batch` through every exporter; returns each one's name and
    /// deliveries.
    pub fn export(&mut self, batch: &ExportBatch) -> Vec<(String, Vec<Delivery>)> {
        self.exporters
            .iter_mut()
            .map(|e| (e.name().to_owned(), e.export(batch)))
            .collect()
    }

    /// Sends a feedback score through every exporter.
    pub fn record_feedback(
        &mut self,
        feedback: &crate::Feedback,
        redactor: &Redactor,
    ) -> Vec<(String, Vec<Delivery>)> {
        self.export(&feedback.to_batch(redactor))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn masked_batches_redact_every_body_string() {
        let e = TraceEvent::new(
            "r",
            0,
            ObservationKind::TaskRun,
            "r",
            "note",
            json!({"text": "mail bob@example.com", "n": 1}),
        );
        let (batch, counts) = ExportBatch::masked(&Redactor::builtin(), vec![e]);
        assert_eq!(batch.events()[0].body["text"], "mail [REDACTED:email]");
        assert_eq!(counts["email"], 1);
    }

    #[test]
    fn state_skips_what_was_delivered() {
        let ev = |seq| TraceEvent::new("r", seq, ObservationKind::TaskRun, "r", "x", json!({}));
        let (batch, _) = ExportBatch::masked(&Redactor::builtin(), vec![ev(0), ev(1)]);
        let mut state = DeliveryState::new();
        state.attempt(&batch.ids()[0]);
        state.settle(&Delivery::Delivered {
            id: batch.ids()[0].clone(),
        });
        let (todo, done) = state.pending(&batch);
        assert_eq!(todo.ids(), vec![batch.ids()[1].clone()]);
        assert_eq!(done.len(), 1);
        assert_eq!(state.records[&batch.ids()[0]].attempts, 1);
    }
}
