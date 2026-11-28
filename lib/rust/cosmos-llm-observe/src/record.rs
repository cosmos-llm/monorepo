//! Eval records: a finished run as a devset candidate (`-1114`).
//!
//! An [`EvalRecord`] holds what went into a run and what came out of it, in a
//! form an evaluator can replay: inputs by field (inline values, or
//! [`ObjectRef`]s for bodies frozen in an
//! [`ObjectStore`](crate::objects::ObjectStore)), outputs by field, the
//! prompt digest (`-1101`), the model, token usage, the outcome, and any
//! feedback labels (`-1125`).
//!
//! **Records are redacted.** The only ways to make one are
//! [`RecordBuilder`] and, with the `agent` feature,
//! `recorder::EvalRecorder`; both mask every string
//! they are given with [`Redactor::mask`]. Fields are read through accessors,
//! so a record cannot be edited into holding raw text afterwards. A record
//! read back from disk is as redacted as when it was written; use
//! [`EvalRecord::rescrub`] on records from anywhere else.
//!
//! **Completeness is honest.** [`EvalRecord::completeness`] lists what is
//! missing ([`Reason`]): a run with no prompt digest is
//! `prompt_identity_missing`, an input that could not be frozen is
//! `snapshot_incomplete`, and so on. A dataset built with
//! `require_complete` leaves such records out.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::feedback::{Feedback, FeedbackLabel};
use crate::objects::{ObjectError, ObjectRef, ObjectStore, Sensitivity};
use crate::payload::mask_value;
use crate::redactor::{RedactionCounts, Redactor};

/// The eval record format version.
pub const EVAL_RECORD_V: u32 = 1;

/// One input field's value.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RecordValue {
    /// A JSON value, masked.
    Inline {
        /// The value.
        value: Value,
    },
    /// A body in an object store.
    Object(ObjectRef),
    /// A body that should have been frozen but could not be.
    Missing {
        /// Why, masked.
        detail: String,
    },
}

/// What a record is missing. See the [module docs](self).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Reason {
    /// No prompt digest was captured, so the prompt can't be identified.
    PromptIdentityMissing,
    /// An input body could not be frozen.
    SnapshotIncomplete,
    /// Two records for the same run disagree (set by dataset builders).
    CrossLedgerCollision,
    /// The run's events were never seen: the record was not built from a
    /// trace.
    TraceNotMaterialized,
    /// The run ended without a verdict or an error.
    OutcomeMissing,
    /// The model was not recorded.
    ModelMissing,
}

/// How the run ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum RecordOutcome {
    /// Complete, and any output contract met.
    Success,
    /// Cut off for length.
    Truncated,
    /// Ended by asking the user something.
    AskedUser,
    /// Todo items still open.
    Unfinished,
    /// Stopped with nothing saying the work was done.
    NoSignal,
    /// Complete, but the declared deliverable is missing or invalid.
    DeliverableInvalid,
    /// The run failed with an error.
    Failed,
    /// Not known.
    #[default]
    Unknown,
}

impl RecordOutcome {
    /// Whether the run succeeded.
    pub fn is_success(self) -> bool {
        self == RecordOutcome::Success
    }
}

/// Token usage across the run.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RecordUsage {
    /// Prompt tokens, every turn.
    pub prompt_tokens: u64,
    /// Completion tokens, every turn.
    pub completion_tokens: u64,
    /// Their total, as reported.
    pub total_tokens: u64,
    /// Dollars charged, when the provider said.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost: Option<f64>,
}

impl RecordUsage {
    /// Usage from token counts.
    pub fn new(prompt_tokens: u64, completion_tokens: u64) -> Self {
        Self {
            prompt_tokens,
            completion_tokens,
            total_tokens: prompt_tokens + completion_tokens,
            cost: None,
        }
    }

    /// Sets the cost.
    #[must_use]
    pub fn with_cost(mut self, cost: Option<f64>) -> Self {
        self.cost = cost;
        self
    }
}

/// One finished run, redacted. See the [module docs](self).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct EvalRecord {
    v: u32,
    run_id: String,
    inputs: BTreeMap<String, RecordValue>,
    outputs: BTreeMap<String, Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    prompt_digest: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    usage: Option<RecordUsage>,
    outcome: RecordOutcome,
    sensitivity: Sensitivity,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    labels: Vec<FeedbackLabel>,
    completeness: Vec<Reason>,
}

impl EvalRecord {
    /// A builder for run `run_id`. See [`RecordBuilder`].
    pub fn builder(run_id: impl Into<String>, redactor: Redactor) -> RecordBuilder {
        RecordBuilder::new(run_id, redactor)
    }

    /// The format version, [`EVAL_RECORD_V`].
    pub fn v(&self) -> u32 {
        self.v
    }

    /// The run.
    pub fn run_id(&self) -> &str {
        &self.run_id
    }

    /// The inputs by field.
    pub fn inputs(&self) -> &BTreeMap<String, RecordValue> {
        &self.inputs
    }

    /// The outputs by field.
    pub fn outputs(&self) -> &BTreeMap<String, Value> {
        &self.outputs
    }

    /// The prompt digest, when captured.
    pub fn prompt_digest(&self) -> Option<&str> {
        self.prompt_digest.as_deref()
    }

    /// The model, when recorded.
    pub fn model(&self) -> Option<&str> {
        self.model.as_deref()
    }

    /// Token usage, when seen.
    pub fn usage(&self) -> Option<&RecordUsage> {
        self.usage.as_ref()
    }

    /// How the run ended.
    pub fn outcome(&self) -> RecordOutcome {
        self.outcome
    }

    /// The record's sensitivity: the declared level, raised to that of any
    /// object it refers to.
    pub fn sensitivity(&self) -> Sensitivity {
        self.sensitivity
    }

    /// Feedback labels, one per score name, with reasons masked.
    pub fn labels(&self) -> &[FeedbackLabel] {
        &self.labels
    }

    /// What is missing; empty for a complete record.
    pub fn completeness(&self) -> &[Reason] {
        &self.completeness
    }

    /// Whether nothing is missing.
    pub fn is_complete(&self) -> bool {
        self.completeness.is_empty()
    }

    /// Adds `feedback` as a label, replacing an earlier one of the same
    /// name. The reason is masked. Returns `false`, changing nothing, when
    /// the feedback is for another run.
    pub fn add_feedback(&mut self, feedback: &Feedback, redactor: &Redactor) -> bool {
        if feedback.run_id != self.run_id {
            return false;
        }
        let mut label = feedback.label();
        label.reason = label.reason.map(|r| redactor.mask(&r).0);
        self.labels.retain(|l| l.name != label.name);
        self.labels.push(label);
        true
    }

    /// Masks every string again: for a record read from a source not known
    /// to have redacted it. Idempotent. Object bodies are not touched; they
    /// were masked (or marked unredacted) when stored.
    #[must_use]
    pub fn rescrub(mut self, redactor: &Redactor) -> Self {
        let mut counts = RedactionCounts::new();
        for value in self.inputs.values_mut() {
            match value {
                RecordValue::Inline { value } => *value = mask_value(redactor, value, &mut counts),
                RecordValue::Missing { detail } => *detail = redactor.mask(detail).0,
                RecordValue::Object(_) => {}
            }
        }
        for value in self.outputs.values_mut() {
            *value = mask_value(redactor, value, &mut counts);
        }
        for label in &mut self.labels {
            label.reason = label.reason.take().map(|r| redactor.mask(&r).0);
        }
        self.run_id = redactor.mask(&self.run_id).0;
        self
    }
}

/// Builds an [`EvalRecord`], masking everything it is given.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::record::{EvalRecord, Reason, RecordOutcome};
/// use cosmos_llm_observe::Redactor;
/// use serde_json::json;
///
/// let record = EvalRecord::builder("run-1", Redactor::builtin())
///     .input("question", json!("Email bob@example.com?"))
///     .output("answer", json!("done"))
///     .model("m-1")
///     .outcome(RecordOutcome::Success)
///     .traced()
///     .build();
///
/// assert_eq!(record.inputs()["question"], cosmos_llm_observe::record::RecordValue::Inline {
///     value: json!("Email [REDACTED:email]?"),
/// });
/// // No prompt digest was given.
/// assert_eq!(record.completeness(), [Reason::PromptIdentityMissing]);
/// ```
#[derive(Debug, Clone)]
pub struct RecordBuilder {
    redactor: Redactor,
    record: EvalRecord,
    snapshot_failed: bool,
    traced: bool,
}

impl RecordBuilder {
    /// A builder for run `run_id`.
    pub fn new(run_id: impl Into<String>, redactor: Redactor) -> Self {
        let run_id = redactor.mask(&run_id.into()).0;
        Self {
            redactor,
            record: EvalRecord {
                v: EVAL_RECORD_V,
                run_id,
                inputs: BTreeMap::new(),
                outputs: BTreeMap::new(),
                prompt_digest: None,
                model: None,
                usage: None,
                outcome: RecordOutcome::Unknown,
                sensitivity: Sensitivity::default(),
                labels: Vec::new(),
                completeness: Vec::new(),
            },
            snapshot_failed: false,
            traced: false,
        }
    }

    fn mask(&self, value: &Value) -> Value {
        mask_value(&self.redactor, value, &mut RedactionCounts::new())
    }

    /// Sets an inline input, masked.
    #[must_use]
    pub fn input(mut self, field: impl Into<String>, value: Value) -> Self {
        let value = self.mask(&value);
        self.record
            .inputs
            .insert(field.into(), RecordValue::Inline { value });
        self
    }

    /// Sets an input to a stored body.
    #[must_use]
    pub fn input_object(mut self, field: impl Into<String>, object: ObjectRef) -> Self {
        self.record
            .inputs
            .insert(field.into(), RecordValue::Object(object));
        self
    }

    /// Records that an input's body could not be frozen, which makes the
    /// record `snapshot_incomplete`.
    #[must_use]
    pub fn input_missing(mut self, field: impl Into<String>, detail: &str) -> Self {
        let detail = self.redactor.mask(detail).0;
        self.snapshot_failed = true;
        self.record
            .inputs
            .insert(field.into(), RecordValue::Missing { detail });
        self
    }

    /// Freezes `bytes` into `store` as input `field`, or records the
    /// failure as [`input_missing`](Self::input_missing).
    #[must_use]
    pub fn freeze(
        self,
        field: impl Into<String>,
        store: &ObjectStore,
        bytes: &[u8],
        media_type: &str,
        sensitivity: Sensitivity,
    ) -> Self {
        let result = store.put(bytes, media_type, sensitivity, &self.redactor);
        self.object_result(field, result)
    }

    /// Freezes the file at `path` into `store` as input `field`, or records
    /// the failure.
    #[must_use]
    pub fn freeze_file(
        self,
        field: impl Into<String>,
        store: &ObjectStore,
        path: impl AsRef<std::path::Path>,
        media_type: &str,
        sensitivity: Sensitivity,
    ) -> Self {
        let result = store.freeze_file(path, media_type, sensitivity, &self.redactor);
        self.object_result(field, result)
    }

    fn object_result(
        self,
        field: impl Into<String>,
        result: Result<ObjectRef, ObjectError>,
    ) -> Self {
        match result {
            Ok(object) => self.input_object(field, object),
            Err(e) => {
                let detail = e.to_string();
                self.input_missing(field, &detail)
            }
        }
    }

    /// Sets an output, masked.
    #[must_use]
    pub fn output(mut self, field: impl Into<String>, value: Value) -> Self {
        let value = self.mask(&value);
        self.record.outputs.insert(field.into(), value);
        self
    }

    /// The prompt's digest, e.g. `PlanDigest::whole` from
    /// `cosmos-llm-context`.
    #[must_use]
    pub fn prompt_digest(mut self, digest: impl Into<String>) -> Self {
        self.record.prompt_digest = Some(digest.into());
        self
    }

    /// The model id.
    #[must_use]
    pub fn model(mut self, model: impl Into<String>) -> Self {
        self.record.model = Some(model.into());
        self
    }

    /// Token usage.
    #[must_use]
    pub fn usage(mut self, usage: RecordUsage) -> Self {
        self.record.usage = Some(usage);
        self
    }

    /// How the run ended.
    #[must_use]
    pub fn outcome(mut self, outcome: RecordOutcome) -> Self {
        self.record.outcome = outcome;
        self
    }

    /// The declared sensitivity; objects can only raise it.
    #[must_use]
    pub fn sensitivity(mut self, sensitivity: Sensitivity) -> Self {
        self.record.sensitivity = sensitivity;
        self
    }

    /// Marks the record as built from the run's own events.
    #[must_use]
    pub fn traced(mut self) -> Self {
        self.traced = true;
        self
    }

    /// Adds a feedback label (see [`EvalRecord::add_feedback`]).
    #[must_use]
    pub fn feedback(mut self, feedback: &Feedback) -> Self {
        let redactor = self.redactor.clone();
        self.record.add_feedback(feedback, &redactor);
        self
    }

    /// The record, with its sensitivity and completeness worked out.
    pub fn build(self) -> EvalRecord {
        let mut record = self.record;
        for value in record.inputs.values() {
            if let RecordValue::Object(object) = value {
                record.sensitivity = record.sensitivity.max(object.sensitivity);
            }
        }
        let mut reasons = Vec::new();
        if record.prompt_digest.is_none() {
            reasons.push(Reason::PromptIdentityMissing);
        }
        if self.snapshot_failed {
            reasons.push(Reason::SnapshotIncomplete);
        }
        if !self.traced {
            reasons.push(Reason::TraceNotMaterialized);
        }
        if record.outcome == RecordOutcome::Unknown {
            reasons.push(Reason::OutcomeMissing);
        }
        if record.model.is_none() {
            reasons.push(Reason::ModelMissing);
        }
        record.completeness = reasons;
        record
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn complete() -> RecordBuilder {
        EvalRecord::builder("run-1", Redactor::builtin())
            .prompt_digest("0123456789abcdef")
            .model("m")
            .outcome(RecordOutcome::Success)
            .traced()
    }

    #[test]
    fn a_full_record_is_complete() {
        assert!(complete().build().is_complete());
    }

    #[test]
    fn every_missing_piece_is_named() {
        let r = EvalRecord::builder("r", Redactor::builtin())
            .input_missing("doc", "could not read /home/eve/a.md")
            .build();
        assert_eq!(
            r.completeness(),
            [
                Reason::PromptIdentityMissing,
                Reason::SnapshotIncomplete,
                Reason::TraceNotMaterialized,
                Reason::OutcomeMissing,
                Reason::ModelMissing,
            ]
        );
        assert_eq!(
            r.inputs()["doc"],
            RecordValue::Missing {
                detail: "could not read [REDACTED:local_path]".into()
            }
        );
    }

    #[test]
    fn objects_raise_sensitivity() {
        let store = ObjectStore::memory();
        let r = complete()
            .freeze("img", &store, &[0, 255], "image/png", Sensitivity::Public)
            .sensitivity(Sensitivity::Public)
            .build();
        assert_eq!(r.sensitivity(), Sensitivity::Private);
    }

    #[test]
    fn feedback_reasons_are_masked_and_replaced_by_name() {
        let r = Redactor::builtin();
        let mut rec = complete().build();
        assert!(rec.add_feedback(&Feedback::thumbs("run-1", true, None), &r));
        assert!(rec.add_feedback(
            &Feedback::thumbs("run-1", false, Some("ask bob@example.com".into())),
            &r
        ));
        assert!(!rec.add_feedback(&Feedback::thumbs("other", true, None), &r));
        assert_eq!(rec.labels().len(), 1);
        assert_eq!(
            rec.labels()[0].reason.as_deref(),
            Some("ask [REDACTED:email]")
        );
    }

    #[test]
    fn rescrub_masks_records_from_elsewhere() {
        let raw = json!({
            "v": 1, "run_id": "r", "outcome": "success", "sensitivity": "internal",
            "inputs": {"q": {"type": "inline", "value": {"to": "bob@example.com"}}},
            "outputs": {"answer": "see /home/eve/x"},
            "completeness": []
        });
        let rec: EvalRecord = serde_json::from_value(raw).unwrap();
        let rec = rec.rescrub(&Redactor::builtin());
        assert_eq!(
            rec.inputs()["q"],
            RecordValue::Inline {
                value: json!({"to": "[REDACTED:email]"})
            }
        );
        assert_eq!(rec.outputs()["answer"], "see [REDACTED:local_path]");
    }
}
