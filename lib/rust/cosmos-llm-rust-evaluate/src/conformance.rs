//! Protocol conformance: does a model follow the output protocol a module
//! depends on?
//!
//! Task metrics ask whether an answer is right. Conformance asks whether the
//! reply was well-formed enough to use at all: parsed with no warnings, with
//! every required part present. A model that gets the answer right in a
//! malformed reply still breaks the program that reads it.
//!
//! This module is the pure half. A runner (`Conformance` in
//! `cosmos-llm-predict`) calls the model, drains its whole reply through the
//! parser, and records what it saw as an [`Observation`]. [`classify`] turns
//! that into an [`Outcome`] by ordered rules, and a [`ConformanceReport`]
//! collects one row per example with its rates. A
//! [`DailyStat`](crate::ratchet::DailyStat) built from reports feeds the
//! [`ratchet`](crate::ratchet).
//!
//! ```
//! use cosmos_llm_evaluate::conformance::{classify, DegradedReason, Observation, Outcome};
//!
//! // A clean result with one warning after it is degraded, not shipped.
//! let seen = Observation::complete().with_warning("duplicate <SHIP> skipped at byte 912");
//! assert!(matches!(classify(&seen), Outcome::Degraded { reason: DegradedReason::Warning, .. }));
//! assert_eq!(classify(&Observation::complete()), Outcome::Shipped);
//! ```

use serde::{Deserialize, Serialize};

/// The report version this crate reads and writes.
pub const REPORT_VERSION: u32 = 1;

/// How far a reply got towards a usable result.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
#[non_exhaustive]
pub enum ResultState {
    /// The reply never produced a result.
    #[default]
    Absent,
    /// A result, but some required part never closed.
    Incomplete {
        /// What was missing, e.g. the panel roles that did not report.
        missing: Vec<String>,
    },
    /// A result with every required part.
    Complete,
}

/// What a runner saw while draining one reply through the parser.
///
/// Record everything: the whole stream is drained before deciding, so a
/// warning that comes after the result still counts.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Observation {
    /// The parser's error, when the reply broke the protocol's structure.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parse_error: Option<String>,
    /// Any other error: the call failed, or the runner did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// The parser's soft warnings, in order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
    /// How far the reply got.
    #[serde(default)]
    pub result: ResultState,
}

impl Observation {
    /// A reply with a complete result and nothing else wrong.
    pub fn complete() -> Self {
        Self {
            result: ResultState::Complete,
            ..Self::default()
        }
    }

    /// A reply whose result is missing `missing`.
    pub fn incomplete<I, S>(missing: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self {
            result: ResultState::Incomplete {
                missing: missing.into_iter().map(Into::into).collect(),
            },
            ..Self::default()
        }
    }

    /// A reply the parser rejected.
    pub fn parse_failed(error: impl Into<String>) -> Self {
        Self {
            parse_error: Some(error.into()),
            ..Self::default()
        }
    }

    /// A call or runner that failed.
    pub fn errored(error: impl Into<String>) -> Self {
        Self {
            error: Some(error.into()),
            ..Self::default()
        }
    }

    /// Adds a parser warning.
    #[must_use]
    pub fn with_warning(mut self, warning: impl Into<String>) -> Self {
        self.warnings.push(warning.into());
        self
    }

    /// Whether the parse was clean: no parser error and no warning.
    pub fn clean_parse(&self) -> bool {
        self.parse_error.is_none() && self.warnings.is_empty()
    }
}

/// Why a reply was usable only in part.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum DegradedReason {
    /// The parser rejected the reply's structure.
    ParseError,
    /// The parser tolerated something, and said so.
    Warning,
    /// A result arrived without every required part.
    IncompleteResult,
}

impl DegradedReason {
    /// The `snake_case` name.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ParseError => "parse_error",
            Self::Warning => "warning",
            Self::IncompleteResult => "incomplete_result",
        }
    }
}

/// Why a reply was not usable.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum FailedReason {
    /// Something other than the parser failed.
    Error,
    /// The reply ended without a result.
    NoResult,
}

impl FailedReason {
    /// The `snake_case` name.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Error => "error",
            Self::NoResult => "no_result",
        }
    }
}

/// How one run went.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
#[non_exhaustive]
pub enum Outcome {
    /// A clean, complete result.
    Shipped,
    /// A result, but the protocol was not followed cleanly.
    Degraded {
        /// Why.
        reason: DegradedReason,
        /// The error, the first warning, or what was missing.
        #[serde(default, skip_serializing_if = "String::is_empty")]
        detail: String,
    },
    /// No usable result.
    Failed {
        /// Why.
        reason: FailedReason,
        /// The error, if any.
        #[serde(default, skip_serializing_if = "String::is_empty")]
        detail: String,
    },
}

impl Outcome {
    /// Whether the run shipped.
    pub fn is_shipped(&self) -> bool {
        matches!(self, Self::Shipped)
    }

    /// Whether the outcome says something about the model's protocol
    /// following: every degraded run, and a run that ended with no result.
    /// A failed call says something about the network or the provider
    /// instead, and is not counted.
    pub fn is_protocol_problem(&self) -> bool {
        matches!(
            self,
            Self::Degraded { .. }
                | Self::Failed {
                    reason: FailedReason::NoResult,
                    ..
                }
        )
    }

    /// The reason as a `snake_case` string, or `shipped`.
    pub fn reason(&self) -> &'static str {
        match self {
            Self::Shipped => "shipped",
            Self::Degraded { reason, .. } => reason.as_str(),
            Self::Failed { reason, .. } => reason.as_str(),
        }
    }
}

/// Classifies one run. The first rule that matches wins:
///
/// 1. A parser error is `degraded` (`parse_error`), with the error.
/// 2. Any other error is `failed` (`error`).
/// 3. Any warning is `degraded` (`warning`), even one after the result.
/// 4. A result missing a required part is `degraded` (`incomplete_result`).
/// 5. A complete result is `shipped`.
/// 6. No result is `failed` (`no_result`).
///
/// These are open-design's conformance rules. A warning outranks a missing
/// result: a stream that warned and then died is protocol-degraded, not
/// merely incomplete.
pub fn classify(seen: &Observation) -> Outcome {
    if let Some(error) = &seen.parse_error {
        return Outcome::Degraded {
            reason: DegradedReason::ParseError,
            detail: error.clone(),
        };
    }
    if let Some(error) = &seen.error {
        return Outcome::Failed {
            reason: FailedReason::Error,
            detail: error.clone(),
        };
    }
    if let Some(first) = seen.warnings.first() {
        let more = seen.warnings.len() - 1;
        return Outcome::Degraded {
            reason: DegradedReason::Warning,
            detail: if more == 0 {
                first.clone()
            } else {
                format!("{first} (and {more} more)")
            },
        };
    }
    match &seen.result {
        ResultState::Incomplete { missing } => Outcome::Degraded {
            reason: DegradedReason::IncompleteResult,
            detail: format!("missing: {}", missing.join(", ")),
        },
        ResultState::Complete => Outcome::Shipped,
        ResultState::Absent => Outcome::Failed {
            reason: FailedReason::NoResult,
            detail: String::new(),
        },
    }
}

/// One example's run.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ConformanceRow {
    /// The example's position in the devset.
    pub index: usize,
    /// How it went.
    pub outcome: Outcome,
    /// Whether the parse was clean: no parser error and no warning.
    pub clean_parse: bool,
}

impl ConformanceRow {
    /// Classifies `seen` as row `index`.
    pub fn from_observation(index: usize, seen: &Observation) -> Self {
        Self {
            index,
            outcome: classify(seen),
            clean_parse: seen.clean_parse(),
        }
    }
}

/// One model's conformance to one module's protocol over a devset.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ConformanceReport {
    /// The format version; [`REPORT_VERSION`].
    pub v: u32,
    /// The model, as its runner names it.
    pub model: String,
    /// The module or protocol under test.
    pub module: String,
    /// One row per example, in devset order.
    pub rows: Vec<ConformanceRow>,
}

impl ConformanceReport {
    /// A current-version report; rows are sorted by index.
    pub fn new(
        model: impl Into<String>,
        module: impl Into<String>,
        mut rows: Vec<ConformanceRow>,
    ) -> Self {
        rows.sort_by_key(|r| r.index);
        Self {
            v: REPORT_VERSION,
            model: model.into(),
            module: module.into(),
            rows,
        }
    }

    /// How many runs there were.
    pub fn runs(&self) -> usize {
        self.rows.len()
    }

    /// How many shipped.
    pub fn shipped(&self) -> usize {
        self.rows.iter().filter(|r| r.outcome.is_shipped()).count()
    }

    /// How many were degraded.
    pub fn degraded(&self) -> usize {
        self.rows
            .iter()
            .filter(|r| matches!(r.outcome, Outcome::Degraded { .. }))
            .count()
    }

    /// How many failed.
    pub fn failed(&self) -> usize {
        self.rows
            .iter()
            .filter(|r| matches!(r.outcome, Outcome::Failed { .. }))
            .count()
    }

    /// How many parsed cleanly.
    pub fn clean(&self) -> usize {
        self.rows.iter().filter(|r| r.clean_parse).count()
    }

    /// Shipped runs over all runs; 0.0 for an empty report.
    pub fn shipped_rate(&self) -> f64 {
        rate(self.shipped(), self.runs())
    }

    /// Clean parses over all runs; 0.0 for an empty report.
    pub fn clean_parse_rate(&self) -> f64 {
        rate(self.clean(), self.runs())
    }

    /// The first row whose outcome is a protocol problem (see
    /// [`Outcome::is_protocol_problem`]), the one to mark a model's health
    /// with.
    pub fn first_protocol_problem(&self) -> Option<&ConformanceRow> {
        self.rows.iter().find(|r| r.outcome.is_protocol_problem())
    }

    /// One line: `model on module: 90.0% shipped, 95.0% clean (18/20 shipped, ...)`.
    pub fn summary(&self) -> String {
        format!(
            "{} on {}: {:.1}% shipped, {:.1}% clean ({}/{} shipped, {} degraded, {} failed)",
            self.model,
            self.module,
            self.shipped_rate() * 100.0,
            self.clean_parse_rate() * 100.0,
            self.shipped(),
            self.runs(),
            self.degraded(),
            self.failed()
        )
    }
}

fn rate(n: usize, of: usize) -> f64 {
    if of == 0 {
        0.0
    } else {
        n as f64 / of as f64
    }
}
