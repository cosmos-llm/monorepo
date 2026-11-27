//! A weighted judge panel that decides whether a draft ships, and the
//! records of a critique run.
//!
//! An LLM-as-judge metric gives one score per example. A panel *drives
//! revisions*: each round, several judges score a draft and list blocking
//! problems, the host combines their scores, and the draft ships only when
//! the composite clears the threshold *and* nothing blocking is left.
//! Otherwise the must-fix items go back to the author for another round, up
//! to `max_rounds`, after which a [`Fallback`] picks what to return.
//!
//! Everything here is data and pure functions. The loop that calls an
//! author and judges is `Critique` in `cosmos-llm-predict`.
//!
//! ```
//! use cosmos_llm_evaluate::panel::{Decision, JudgeSpec, Judgment, Panel};
//!
//! let panel = Panel::new(vec![
//!     JudgeSpec::new("author", 0.0),
//!     JudgeSpec::new("critic", 0.6),
//!     JudgeSpec::new("copy", 0.4),
//! ]);
//! let round = panel.close_round(1, vec![
//!     Judgment::new("author").notes("Tightened the headline."),
//!     Judgment::new("critic").score(9.0).must_fix(["Cite the benchmark."]),
//!     Judgment::new("copy").score(8.0),
//! ]);
//! assert_eq!(round.composite, Some(8.6));
//! assert_eq!(round.must_fix_count, 1);
//! assert_eq!(round.decision, Decision::Revise); // a blocker outranks a good score
//! ```
//!
//! ## Rules the host enforces
//!
//! - **Missing judges do not drag the score down.** The composite is
//!   re-normalized over the judges that actually scored. A judge whose call
//!   was truncated, refused, or failed has no score, not a zero.
//! - **Weight 0 is heard but does not score.** The author can sit on the
//!   panel; its notes and must-fix items count, its score does not.
//! - **Self-reported totals are never trusted.** A composite a model claims
//!   is re-computed, and a difference over [`MISMATCH_TOLERANCE`] is a
//!   [`PanelWarning::CompositeMismatch`].
//! - **Copied criticism is flagged.** A judge whose must-fix list repeats
//!   another judge's (ignoring case and whitespace) is a
//!   [`PanelWarning::WeakDebate`]: the panel is echoing, not debating.

use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::error::EvaluateError;
use crate::metric::Values;

/// The panel format version this crate reads and writes.
pub const PANEL_VERSION: u32 = 1;

/// The composite a draft needs to ship unless told otherwise, on
/// [`DEFAULT_SCALE`].
pub const DEFAULT_THRESHOLD: f64 = 8.0;

/// The top of the scoring scale unless told otherwise.
pub const DEFAULT_SCALE: f64 = 10.0;

/// How many rounds a panel runs unless told otherwise.
pub const DEFAULT_MAX_ROUNDS: u32 = 3;

/// How far a claimed composite may be from the host's before it is a
/// mismatch.
pub const MISMATCH_TOLERANCE: f64 = 0.01;

/// What to return when no round converged.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum Fallback {
    /// The highest-scoring round; the later one on a tie.
    ShipBest,
    /// The last round.
    ShipLast,
    /// Nothing.
    Fail,
}

/// One seat on the panel.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct JudgeSpec {
    /// The judge's role, unique on the panel, e.g. `critic`.
    pub role: String,
    /// The share of the composite this judge's score carries. Zero means
    /// heard but not scored.
    pub weight: f64,
    /// Named sub-scores the judge should report.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dimensions: Vec<String>,
    /// What the judge looks for, shown to it.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub rubric: String,
}

impl JudgeSpec {
    /// A judge with no dimensions or rubric.
    pub fn new(role: impl Into<String>, weight: f64) -> Self {
        Self {
            role: role.into(),
            weight,
            dimensions: Vec::new(),
            rubric: String::new(),
        }
    }

    /// Sets the dimensions.
    #[must_use]
    pub fn dimensions<I, S>(mut self, dimensions: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.dimensions = dimensions.into_iter().map(Into::into).collect();
        self
    }

    /// Sets the rubric.
    #[must_use]
    pub fn rubric(mut self, rubric: impl Into<String>) -> Self {
        self.rubric = rubric.into();
        self
    }
}

/// The panel: its judges and when a draft ships.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Panel {
    /// The format version; [`PANEL_VERSION`].
    pub v: u32,
    /// The judges, in reporting order.
    pub judges: Vec<JudgeSpec>,
    /// The composite a round needs to ship.
    #[serde(default = "default_threshold")]
    pub threshold: f64,
    /// The top of the scoring scale; scores run from 0 to this.
    #[serde(default = "default_scale")]
    pub scale: f64,
    /// The most rounds to run.
    #[serde(default = "default_max_rounds")]
    pub max_rounds: u32,
    /// What to return when no round converges.
    #[serde(default = "default_fallback")]
    pub fallback: Fallback,
}

fn default_threshold() -> f64 {
    DEFAULT_THRESHOLD
}
fn default_scale() -> f64 {
    DEFAULT_SCALE
}
fn default_max_rounds() -> u32 {
    DEFAULT_MAX_ROUNDS
}
fn default_fallback() -> Fallback {
    Fallback::ShipBest
}

/// One judge's verdict on one draft.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Judgment {
    /// The judge's role.
    pub role: String,
    /// The overall score, or `None` when the judge gave none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub score: Option<f64>,
    /// Sub-scores by dimension name.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub dims: BTreeMap<String, f64>,
    /// Problems that block shipping.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub must_fix: Vec<String>,
    /// Anything else the judge said.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub notes: String,
}

impl Judgment {
    /// An empty judgment from `role`.
    pub fn new(role: impl Into<String>) -> Self {
        Self {
            role: role.into(),
            score: None,
            dims: BTreeMap::new(),
            must_fix: Vec::new(),
            notes: String::new(),
        }
    }

    /// Sets the score.
    #[must_use]
    pub fn score(mut self, score: f64) -> Self {
        self.score = Some(score);
        self
    }

    /// Adds a dimension score.
    #[must_use]
    pub fn dim(mut self, name: impl Into<String>, score: f64) -> Self {
        self.dims.insert(name.into(), score);
        self
    }

    /// Sets the must-fix items.
    #[must_use]
    pub fn must_fix<I, S>(mut self, items: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.must_fix = items.into_iter().map(Into::into).collect();
        self
    }

    /// Sets the notes.
    #[must_use]
    pub fn notes(mut self, notes: impl Into<String>) -> Self {
        self.notes = notes.into();
        self
    }

    /// Lowers a judge's output values into a judgment.
    ///
    /// Reads `score` (a number, or a string holding one), `must_fix` (a list
    /// of strings, or one string), `notes`, and `dims` (an object of
    /// numbers). Blank must-fix items are dropped. A missing score is
    /// `None`; nothing else is required.
    ///
    /// # Errors
    ///
    /// Returns [`EvaluateError::Metric`] naming the field whose value has
    /// the wrong shape.
    ///
    /// ```
    /// use cosmos_llm_evaluate::panel::Judgment;
    /// use serde_json::json;
    ///
    /// let values = json!({ "score": "7.5", "must_fix": ["Fix contrast", " "], "notes": "ok" });
    /// let judgment = Judgment::from_values("a11y", values.as_object().unwrap()).unwrap();
    /// assert_eq!(judgment.score, Some(7.5));
    /// assert_eq!(judgment.must_fix, ["Fix contrast"]);
    /// ```
    pub fn from_values(role: impl Into<String>, values: &Values) -> Result<Self, EvaluateError> {
        let role = role.into();
        let bad = |field: &str, value: &Value| {
            EvaluateError::Metric(format!(
                "judge '{role}' returned an unusable '{field}': {value}"
            ))
        };
        let mut judgment = Self::new(role.clone());
        judgment.score = match values.get("score") {
            None | Some(Value::Null) => None,
            Some(value) => Some(number(value).ok_or_else(|| bad("score", value))?),
        };
        judgment.must_fix = match values.get("must_fix") {
            None | Some(Value::Null) => Vec::new(),
            Some(Value::String(item)) => vec![item.clone()],
            Some(Value::Array(items)) => items
                .iter()
                .map(|item| match item {
                    Value::String(text) => Ok(text.clone()),
                    other => Err(bad("must_fix", other)),
                })
                .collect::<Result<_, _>>()?,
            Some(other) => return Err(bad("must_fix", other)),
        };
        judgment.must_fix.retain(|item| !item.trim().is_empty());
        judgment.notes = match values.get("notes") {
            None | Some(Value::Null) => String::new(),
            Some(Value::String(text)) => text.clone(),
            Some(other) => other.to_string(),
        };
        if let Some(dims) = values.get("dims").filter(|v| !v.is_null()) {
            let Value::Object(dims) = dims else {
                return Err(bad("dims", dims));
            };
            for (name, value) in dims {
                let score = number(value).ok_or_else(|| bad("dims", value))?;
                judgment.dims.insert(name.clone(), score);
            }
        }
        Ok(judgment)
    }
}

fn number(value: &Value) -> Option<f64> {
    match value {
        Value::Number(n) => n.as_f64(),
        Value::String(text) => text.trim().parse().ok(),
        _ => None,
    }
}

/// What the host decided after a round.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum Decision {
    /// The composite cleared the threshold and nothing blocks.
    Ship,
    /// Not yet; another round is allowed.
    Revise,
    /// Not yet, and no rounds are left.
    Stop,
}

/// Something the host noticed that does not stop the run.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
#[non_exhaustive]
pub enum PanelWarning {
    /// A judge's must-fix items all repeat another judge's.
    WeakDebate {
        /// The judge that repeated.
        role: String,
        /// The judge it repeated.
        copies: String,
    },
    /// A judge gave no verdict: its call failed, was truncated, or was
    /// refused. It is excluded from the round.
    JudgeFailed {
        /// The judge.
        role: String,
        /// Why.
        reason: String,
    },
    /// A judgment from a role not on the panel. Ignored.
    UnknownRole {
        /// The role.
        role: String,
    },
    /// A second judgment from the same role in one round. Dropped; the
    /// first one counts.
    DuplicateRole {
        /// The role.
        role: String,
    },
    /// A score outside `0..=scale`, clamped into it. A score that is not a
    /// number at all is dropped instead.
    ScoreClamped {
        /// The judge.
        role: String,
        /// The score as given.
        given: f64,
    },
    /// A claimed composite differs from the host's by more than
    /// [`MISMATCH_TOLERANCE`].
    CompositeMismatch {
        /// The round.
        round: u32,
        /// What was claimed.
        claimed: f64,
        /// What the host computed, or `None` when no judge scored.
        actual: Option<f64>,
    },
    /// A ship claim, or events, for a round the host never closed or had
    /// already closed. Dropped.
    RoundNotOpen {
        /// The round.
        round: u32,
    },
}

/// One closed round.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Round {
    /// The round number, from 1.
    pub n: u32,
    /// The judgments that counted, in panel order.
    pub judgments: Vec<Judgment>,
    /// The host's composite, or `None` when no weighted judge scored.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub composite: Option<f64>,
    /// Distinct must-fix items across the panel.
    pub must_fix_count: usize,
    /// What the host decided.
    pub decision: Decision,
    /// What the host noticed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<PanelWarning>,
}

/// How a critique run ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
#[non_exhaustive]
pub enum CritiqueStatus {
    /// A round shipped.
    Converged,
    /// No round shipped; the fallback picked one.
    Fallback {
        /// [`Fallback::ShipBest`] or [`Fallback::ShipLast`].
        kind: Fallback,
    },
    /// No round shipped and nothing was returned.
    Failed,
}

/// The record of a whole critique run.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct CritiqueReport {
    /// The format version; [`PANEL_VERSION`].
    pub v: u32,
    /// Every closed round, in order.
    pub rounds: Vec<Round>,
    /// How it ended.
    pub status: CritiqueStatus,
    /// The round whose draft is returned, or `None` when the run failed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chosen: Option<u32>,
    /// The panel's scale, so a composite can be read without the panel.
    pub scale: f64,
    /// Why the run stopped before its rounds ran out, e.g. the author's
    /// call failed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stopped: Option<String>,
}

impl CritiqueReport {
    /// The chosen round.
    pub fn chosen_round(&self) -> Option<&Round> {
        let n = self.chosen?;
        self.rounds.iter().find(|r| r.n == n)
    }

    /// The chosen round's composite.
    pub fn composite(&self) -> Option<f64> {
        self.chosen_round()?.composite
    }

    /// The chosen round's must-fix count, or `None` when nothing was chosen.
    pub fn must_fix_count(&self) -> Option<usize> {
        Some(self.chosen_round()?.must_fix_count)
    }

    /// Every warning, from every round.
    pub fn warnings(&self) -> impl Iterator<Item = &PanelWarning> {
        self.rounds.iter().flat_map(|r| r.warnings.iter())
    }
}

/// Lowercases and collapses whitespace, for comparing must-fix items.
pub fn normalize_item(item: &str) -> String {
    item.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

impl Panel {
    /// A panel of `judges` with the default threshold, scale, rounds and
    /// fallback ([`Fallback::ShipBest`]).
    pub fn new(judges: Vec<JudgeSpec>) -> Self {
        Self {
            v: PANEL_VERSION,
            judges,
            threshold: DEFAULT_THRESHOLD,
            scale: DEFAULT_SCALE,
            max_rounds: DEFAULT_MAX_ROUNDS,
            fallback: Fallback::ShipBest,
        }
    }

    /// Sets the threshold.
    #[must_use]
    pub fn threshold(mut self, threshold: f64) -> Self {
        self.threshold = threshold;
        self
    }

    /// Sets the scale.
    #[must_use]
    pub fn scale(mut self, scale: f64) -> Self {
        self.scale = scale;
        self
    }

    /// Sets the most rounds to run.
    #[must_use]
    pub fn max_rounds(mut self, rounds: u32) -> Self {
        self.max_rounds = rounds;
        self
    }

    /// Sets the fallback.
    #[must_use]
    pub fn fallback(mut self, fallback: Fallback) -> Self {
        self.fallback = fallback;
        self
    }

    /// Checks the panel is usable.
    ///
    /// # Errors
    ///
    /// Returns [`EvaluateError::Config`] for a newer version, no judges, a
    /// duplicate role, a negative or non-finite weight, no positive weight,
    /// a scale that is not positive, a threshold outside `0..=scale`, or
    /// zero rounds.
    pub fn validate(&self) -> Result<(), EvaluateError> {
        let fail = |msg: String| Err(EvaluateError::Config(msg));
        if self.v > PANEL_VERSION {
            return fail(format!(
                "panel version {} is newer than this crate reads ({PANEL_VERSION})",
                self.v
            ));
        }
        if self.judges.is_empty() {
            return fail("a panel needs at least one judge".to_owned());
        }
        let mut seen = BTreeSet::new();
        for judge in &self.judges {
            if !seen.insert(judge.role.as_str()) {
                return fail(format!("panel role '{}' appears twice", judge.role));
            }
            if !judge.weight.is_finite() || judge.weight < 0.0 {
                return fail(format!(
                    "judge '{}' has weight {}; weights must be finite and non-negative",
                    judge.role, judge.weight
                ));
            }
        }
        if !self.judges.iter().any(|j| j.weight > 0.0) {
            return fail("a panel needs at least one judge with a positive weight".to_owned());
        }
        if !self.scale.is_finite() || self.scale <= 0.0 {
            return fail(format!("panel scale must be positive, got {}", self.scale));
        }
        if !(0.0..=self.scale).contains(&self.threshold) {
            return fail(format!(
                "panel threshold {} is outside 0..={}",
                self.threshold, self.scale
            ));
        }
        if self.max_rounds == 0 {
            return fail("a panel needs at least one round".to_owned());
        }
        Ok(())
    }

    /// The judge seated as `role`.
    pub fn judge(&self, role: &str) -> Option<&JudgeSpec> {
        self.judges.iter().find(|j| j.role == role)
    }

    /// The weight each scoring judge carries once missing judges are
    /// removed: the panel weights of the judges with a positive weight and a
    /// finite score, re-normalized to sum to 1. Empty when none scored.
    ///
    /// Judgments from roles not on the panel are ignored, and only the
    /// first judgment from a role counts.
    pub fn effective_weights(&self, judgments: &[Judgment]) -> Vec<(String, f64)> {
        let mut seen = BTreeSet::new();
        let scored: Vec<(&str, f64)> = judgments
            .iter()
            .filter(|j| seen.insert(j.role.as_str()))
            .filter(|j| j.score.is_some_and(f64::is_finite))
            .filter_map(|j| {
                let weight = self.judge(&j.role)?.weight;
                (weight > 0.0).then_some((j.role.as_str(), weight))
            })
            .collect();
        let total: f64 = scored.iter().map(|(_, w)| w).sum();
        scored
            .into_iter()
            .map(|(role, w)| (role.to_owned(), w / total))
            .collect()
    }

    /// The weighted mean of the scores given, over
    /// [`Panel::effective_weights`]. `None` when no judge with a positive
    /// weight scored.
    ///
    /// The result is rounded to four decimals, so a composite reads the same
    /// in a report as in a comparison.
    pub fn composite(&self, judgments: &[Judgment]) -> Option<f64> {
        let weights = self.effective_weights(judgments);
        if weights.is_empty() {
            return None;
        }
        let sum: f64 = weights
            .iter()
            .filter_map(|(role, w)| {
                let judgment = judgments.iter().find(|j| &j.role == role)?;
                Some(judgment.score? * w)
            })
            .sum();
        Some((sum * 10_000.0).round() / 10_000.0)
    }

    /// Distinct must-fix items, after [`normalize_item`], from judges on the
    /// panel. Weight does not matter: a blocker from a weight-0 seat still
    /// blocks.
    pub fn must_fix_count(&self, judgments: &[Judgment]) -> usize {
        judgments
            .iter()
            .filter(|j| self.judge(&j.role).is_some())
            .flat_map(|j| j.must_fix.iter().map(|item| normalize_item(item)))
            .collect::<BTreeSet<_>>()
            .len()
    }

    /// Ship when `composite >= threshold` and nothing blocks; otherwise
    /// revise, or stop once round `n` is the last.
    pub fn decide(&self, n: u32, composite: Option<f64>, must_fix_count: usize) -> Decision {
        if composite.is_some_and(|c| c >= self.threshold) && must_fix_count == 0 {
            Decision::Ship
        } else if n >= self.max_rounds {
            Decision::Stop
        } else {
            Decision::Revise
        }
    }

    /// Weak-debate warnings: a judge whose must-fix items are all among
    /// another judge's. Two identical lists warn once, against the earlier
    /// judge.
    pub fn weak_debate(&self, judgments: &[Judgment]) -> Vec<PanelWarning> {
        let sets: Vec<(&str, BTreeSet<String>)> = judgments
            .iter()
            .map(|j| {
                let items = j.must_fix.iter().map(|i| normalize_item(i)).collect();
                (j.role.as_str(), items)
            })
            .collect();
        let mut warnings = Vec::new();
        for (i, (role, items)) in sets.iter().enumerate() {
            if items.is_empty() {
                continue;
            }
            let copied = sets.iter().enumerate().find(|(k, (_, other))| {
                *k != i && items.is_subset(other) && (items != other || *k < i)
            });
            if let Some((_, (copies, _))) = copied {
                warnings.push(PanelWarning::WeakDebate {
                    role: (*role).to_owned(),
                    copies: (*copies).to_owned(),
                });
            }
        }
        warnings
    }

    /// Closes round `n`: drops judgments from unknown or repeated roles,
    /// clamps scores into `0..=scale`, orders judgments as the panel does, computes the
    /// composite and must-fix count, decides, and runs the weak-debate
    /// check.
    pub fn close_round(&self, n: u32, judgments: Vec<Judgment>) -> Round {
        self.close_round_with(n, judgments, Vec::new())
    }

    /// As [`Panel::close_round`], keeping `warnings` gathered while the
    /// round ran (e.g. [`PanelWarning::JudgeFailed`]) ahead of its own.
    pub fn close_round_with(
        &self,
        n: u32,
        judgments: Vec<Judgment>,
        mut warnings: Vec<PanelWarning>,
    ) -> Round {
        let mut kept: Vec<Judgment> = Vec::new();
        for mut judgment in judgments {
            if self.judge(&judgment.role).is_none() {
                warnings.push(PanelWarning::UnknownRole {
                    role: judgment.role,
                });
                continue;
            }
            if kept.iter().any(|k| k.role == judgment.role) {
                warnings.push(PanelWarning::DuplicateRole {
                    role: judgment.role,
                });
                continue;
            }
            if let Some(score) = judgment.score {
                if !score.is_finite() {
                    judgment.score = None;
                } else if !(0.0..=self.scale).contains(&score) {
                    warnings.push(PanelWarning::ScoreClamped {
                        role: judgment.role.clone(),
                        given: score,
                    });
                    judgment.score = Some(score.clamp(0.0, self.scale));
                }
            }
            kept.push(judgment);
        }
        let order = |role: &str| self.judges.iter().position(|j| j.role == role);
        kept.sort_by_key(|j| order(&j.role));
        warnings.extend(self.weak_debate(&kept));
        let composite = self.composite(&kept);
        let must_fix_count = self.must_fix_count(&kept);
        Round {
            n,
            decision: self.decide(n, composite, must_fix_count),
            judgments: kept,
            composite,
            must_fix_count,
            warnings,
        }
    }

    /// A [`PanelWarning::CompositeMismatch`] when `claimed` is more than
    /// [`MISMATCH_TOLERANCE`] from the round's composite.
    pub fn check_claim(&self, round: &Round, claimed: f64) -> Option<PanelWarning> {
        let off = round
            .composite
            .map_or(true, |actual| (actual - claimed).abs() > MISMATCH_TOLERANCE);
        off.then_some(PanelWarning::CompositeMismatch {
            round: round.n,
            claimed,
            actual: round.composite,
        })
    }

    /// The round the fallback returns when none shipped, by number.
    ///
    /// [`Fallback::ShipBest`] takes the highest composite, the later round
    /// on a tie, with unscored rounds ranked last;
    /// [`Fallback::ShipLast`] takes the last round; [`Fallback::Fail`]
    /// takes none.
    pub fn select_fallback(&self, rounds: &[Round]) -> Option<u32> {
        match self.fallback {
            Fallback::Fail => None,
            Fallback::ShipLast => rounds.last().map(|r| r.n),
            Fallback::ShipBest => rounds
                .iter()
                .fold(None::<&Round>, |best, round| match best {
                    Some(b) if rank(b) > rank(round) => Some(b),
                    _ => Some(round),
                })
                .map(|r| r.n),
        }
    }

    /// The report for a run that closed `rounds`: converged on the first
    /// round that shipped, otherwise whatever the fallback picks.
    pub fn conclude(&self, rounds: Vec<Round>, stopped: Option<String>) -> CritiqueReport {
        let shipped = rounds
            .iter()
            .find(|r| r.decision == Decision::Ship)
            .map(|r| r.n);
        let (status, chosen) = match shipped {
            Some(n) => (CritiqueStatus::Converged, Some(n)),
            None => match self.select_fallback(&rounds) {
                Some(n) => (
                    CritiqueStatus::Fallback {
                        kind: self.fallback,
                    },
                    Some(n),
                ),
                None => (CritiqueStatus::Failed, None),
            },
        };
        CritiqueReport {
            v: PANEL_VERSION,
            rounds,
            status,
            chosen,
            scale: self.scale,
            stopped,
        }
    }

    /// The note sent back to the author after a round that did not ship:
    /// the composite against the threshold, every must-fix item by judge,
    /// then the other notes. Ends by asking for the revised draft alone.
    pub fn revision_message(&self, round: &Round) -> String {
        let composite = round
            .composite
            .map_or_else(|| "no score".to_owned(), |c| format!("{c}"));
        let mut lines = vec![
            format!("<critique round=\"{}\">", round.n),
            format!(
                "Round {} scored {composite} against a threshold of {} (scale {}), with {} \
                 blocking item(s).",
                round.n, self.threshold, self.scale, round.must_fix_count
            ),
        ];
        let blockers: Vec<String> = round
            .judgments
            .iter()
            .flat_map(|j| {
                j.must_fix
                    .iter()
                    .map(move |item| format!("- [{}] {item}", j.role))
            })
            .collect();
        if !blockers.is_empty() {
            lines.push(String::new());
            lines.push("Must fix:".to_owned());
            lines.extend(blockers);
        }
        let notes: Vec<String> = round
            .judgments
            .iter()
            .filter(|j| !j.notes.trim().is_empty())
            .map(|j| format!("- [{}] {}", j.role, j.notes.trim()))
            .collect();
        if !notes.is_empty() {
            lines.push(String::new());
            lines.push("Notes:".to_owned());
            lines.extend(notes);
        }
        lines.push(String::new());
        lines.push(
            "Revise the draft to fix every must-fix item and reply with the revised draft \
             only."
                .to_owned(),
        );
        lines.push("</critique>".to_owned());
        lines.join("\n")
    }
}

/// Ranks rounds for [`Fallback::ShipBest`]: scored above unscored, then by
/// composite. The caller keeps the later round on a tie.
fn rank(round: &Round) -> (bool, f64) {
    match round.composite {
        Some(c) => (true, c),
        None => (false, 0.0),
    }
}
