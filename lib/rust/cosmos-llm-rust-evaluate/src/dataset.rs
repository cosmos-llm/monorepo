//! Devsets from eval records (`-1114`).
//!
//! [`Dataset::from_records`] turns `cosmos-llm-observe`
//! [`EvalRecord`]s, which are already redacted, into [`Example`]s: the
//! record's inputs become the example's input fields and its outputs become
//! the labels (the reference answer). Every record left out is listed with
//! why, as an [`Exclusion`].
//!
//! Three rules, in order:
//!
//! 1. A record the caller's [`filter`](Dataset::filter) rejects is
//!    `filtered`.
//! 2. Under [`require_complete`](Dataset::require_complete) (the default), a
//!    record with any completeness [`Reason`] is `incomplete`. Records that
//!    share a run id but differ are all `cross_ledger_collision`; exact
//!    duplicates are kept once.
//! 3. A record at [`Sensitivity::Private`] or above needs
//!    [`promote`](Dataset::promote). It is never included automatically.
//!
//! An input stored as an object becomes the [`RecordValue`]'s JSON (with
//! `"type": "object"` and the sha256), for a program to resolve against the
//! object store.
//!
//! # Examples
//!
//! ```
//! use cosmos_llm_evaluate::dataset::{Dataset, ExclusionReason};
//! use cosmos_llm_observe::record::{EvalRecord, RecordOutcome};
//! use cosmos_llm_observe::Redactor;
//! use serde_json::json;
//!
//! let done = |id: &str| {
//!     EvalRecord::builder(id, Redactor::builtin())
//!         .input("question", json!("2+2?"))
//!         .output("answer", json!("4"))
//!         .model("m")
//!         .outcome(RecordOutcome::Success)
//!         .traced()
//! };
//! let records = vec![done("a").prompt_digest("d").build(), done("b").build()];
//!
//! let built = Dataset::from_records(&records).build();
//! assert_eq!(built.examples.len(), 1);
//! assert_eq!(built.examples[0].inputs()["question"], "2+2?");
//! assert_eq!(built.examples[0].labels()["answer"], "4");
//! assert!(matches!(built.excluded[0].reason, ExclusionReason::Incomplete { .. }));
//! ```

use std::collections::{BTreeMap, BTreeSet};

use cosmos_llm_example::Example;
use cosmos_llm_observe::objects::Sensitivity;
use cosmos_llm_observe::record::{EvalRecord, Reason, RecordValue};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// Why a record was left out of a dataset.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ExclusionReason {
    /// The caller's filter rejected it.
    Filtered,
    /// Something is missing and completeness was required.
    Incomplete {
        /// What.
        reasons: Vec<Reason>,
    },
    /// Its sensitivity needs an explicit promotion.
    NeedsPromotion {
        /// Its sensitivity.
        sensitivity: Sensitivity,
    },
}

/// One record left out.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Exclusion {
    /// The record's run.
    pub run_id: String,
    /// Why.
    pub reason: ExclusionReason,
}

/// What [`Dataset::build`] produced.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct Built {
    /// The devset, in record order.
    pub examples: Vec<Example>,
    /// The run ids behind each example, in the same order.
    pub included: Vec<String>,
    /// Every record left out, with why.
    pub excluded: Vec<Exclusion>,
}

type Filter<'a> = Box<dyn Fn(&EvalRecord) -> bool + 'a>;

/// Builds a devset from records. See the [module docs](self).
pub struct Dataset<'a> {
    records: &'a [EvalRecord],
    filter: Option<Filter<'a>>,
    require_complete: bool,
    promoted: BTreeSet<String>,
}

impl std::fmt::Debug for Dataset<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Dataset")
            .field("records", &self.records.len())
            .field("filtered", &self.filter.is_some())
            .field("require_complete", &self.require_complete)
            .field("promoted", &self.promoted)
            .finish()
    }
}

impl<'a> Dataset<'a> {
    /// A dataset over `records`, requiring completeness.
    pub fn from_records(records: &'a [EvalRecord]) -> Self {
        Self {
            records,
            filter: None,
            require_complete: true,
            promoted: BTreeSet::new(),
        }
    }

    /// Keeps only records `keep` accepts.
    #[must_use]
    pub fn filter(mut self, keep: impl Fn(&EvalRecord) -> bool + 'a) -> Self {
        self.filter = Some(Box::new(keep));
        self
    }

    /// Whether incomplete records are left out (the default).
    #[must_use]
    pub fn require_complete(mut self, require: bool) -> Self {
        self.require_complete = require;
        self
    }

    /// Allows `record` in although it is private or above.
    #[must_use]
    pub fn promote(mut self, record: &EvalRecord) -> Self {
        self.promoted.insert(record.run_id().to_owned());
        self
    }

    /// Runs the rules.
    pub fn build(self) -> Built {
        let mut by_run: BTreeMap<&str, Vec<&EvalRecord>> = BTreeMap::new();
        for r in self.records {
            by_run.entry(r.run_id()).or_default().push(r);
        }
        let collided: BTreeSet<&str> = by_run
            .iter()
            .filter(|(_, rs)| rs.iter().any(|r| *r != rs[0]))
            .map(|(id, _)| *id)
            .collect();

        let mut built = Built {
            examples: Vec::new(),
            included: Vec::new(),
            excluded: Vec::new(),
        };
        let mut seen = BTreeSet::new();
        for record in self.records {
            let id = record.run_id();
            let collision = collided.contains(id);
            // Exact duplicates appear once, in or out.
            if !collision && !seen.insert(id) {
                continue;
            }
            let exclude = |reason| Exclusion {
                run_id: id.to_owned(),
                reason,
            };
            if self.filter.as_ref().is_some_and(|keep| !keep(record)) {
                built.excluded.push(exclude(ExclusionReason::Filtered));
                continue;
            }
            if self.require_complete {
                let mut reasons = record.completeness().to_vec();
                if collision {
                    reasons.push(Reason::CrossLedgerCollision);
                }
                if !reasons.is_empty() {
                    built
                        .excluded
                        .push(exclude(ExclusionReason::Incomplete { reasons }));
                    continue;
                }
            } else if collision && !seen.insert(id) {
                // Without completeness, the first of a colliding run wins.
                continue;
            }
            let sensitivity = record.sensitivity();
            if sensitivity.needs_promotion() && !self.promoted.contains(id) {
                built
                    .excluded
                    .push(exclude(ExclusionReason::NeedsPromotion { sensitivity }));
                continue;
            }
            built.examples.push(example(record));
            built.included.push(id.to_owned());
        }
        built
    }
}

fn example(record: &EvalRecord) -> Example {
    let mut values = Map::new();
    for (field, value) in record.inputs() {
        let v = match value {
            RecordValue::Inline { value } => value.clone(),
            RecordValue::Missing { .. } => Value::Null,
            other => serde_json::to_value(other).unwrap_or(Value::Null),
        };
        values.insert(field.clone(), v);
    }
    let input_keys: Vec<String> = values.keys().cloned().collect();
    for (field, value) in record.outputs() {
        values.entry(field.clone()).or_insert_with(|| value.clone());
    }
    Example::new(values).with_inputs(input_keys)
}
