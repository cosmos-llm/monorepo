//! Proposals: suggested changes with provenance, gated by review or by an
//! evaluation (`-1115`).
//!
//! A [`Proposal`] is data: what it changes ([`ProposalTarget`]), the change
//! ([`Patch`]), why, where the idea came from ([`SourceRef`]s, usually a
//! `cosmos-llm-observe` source packet or eval record), a confidence, and a
//! state (`pending`, `applied`, `rejected` with a reason). Whoever drafts
//! proposals (an LLM signature, an optimizer, a person) is outside this
//! crate.
//!
//! A [`ReviewPolicy`] decides whether one may be applied without a person:
//!
//! - `manual`: always needs review.
//! - `auto_if_trusted`: applies when any source is on the trusted list.
//! - `auto_if_eval_delta`: runs the devset without and with the patch
//!   ([`gate`]) and applies only when the score rises by at least
//!   `min_delta`; otherwise rejects. Both scores are recorded on the
//!   [`Review`]. This is the hook an optimizer plugs into.
//!
//! Applying is idempotent by proposal id. [`Proposal::apply_text`] writes
//! provenance lines (`Source packet: …`, `Proposal: …`) under the patched
//! text and skips lines already there, so applying the same proposal twice
//! writes its provenance once. [`ProposalBook`] keeps proposals by id and
//! never lets a resubmission reset a decided one.

use std::collections::BTreeMap;

use cosmos_llm_example::Example;
use serde::{Deserialize, Serialize};

use crate::error::EvaluateError;
use crate::evaluator::{Evaluator, Program};
use crate::metric::Values;
use crate::report::Report;

/// The proposal format version.
pub const PROPOSAL_V: u32 = 1;

/// The tolerance on an eval delta, so that 0.82 − 0.80 clears 0.02.
const DELTA_EPSILON: f64 = 1e-9;

/// What a proposal changes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ProposalTarget {
    /// A memory entry (`cosmos-llm-memory`).
    Memory {
        /// Its id.
        id: String,
    },
    /// A skill.
    Skill {
        /// Its id.
        id: String,
    },
    /// A signature's instructions.
    Instructions {
        /// The signature's name.
        signature: String,
    },
    /// A signature's demos.
    Demos {
        /// The signature's name.
        signature: String,
    },
}

/// The change.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Patch {
    /// Replace the text.
    Replace {
        /// The new text.
        text: String,
    },
    /// Add to the end of the text.
    Append {
        /// The added text.
        text: String,
    },
    /// Add demos.
    Demos {
        /// The demos, each a map of field values.
        demos: Vec<Values>,
    },
}

/// What a source is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum SourceKind {
    /// A crystallized run (`cosmos-llm-observe` `SourcePacket`).
    Packet,
    /// A run.
    Run,
    /// An eval record.
    Record,
    /// User feedback.
    Feedback,
    /// Another proposal.
    Proposal,
}

impl SourceKind {
    fn label(self) -> &'static str {
        match self {
            SourceKind::Packet => "packet",
            SourceKind::Run => "run",
            SourceKind::Record => "record",
            SourceKind::Feedback => "feedback",
            SourceKind::Proposal => "proposal",
        }
    }
}

/// Where a proposal's idea came from.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SourceRef {
    /// What it is.
    pub kind: SourceKind,
    /// Its id.
    pub id: String,
}

impl SourceRef {
    /// A source.
    pub fn new(kind: SourceKind, id: impl Into<String>) -> Self {
        Self {
            kind,
            id: id.into(),
        }
    }

    /// The provenance line, e.g. `Source packet: 3f2a…`.
    pub fn line(&self) -> String {
        format!("Source {}: {}", self.kind.label(), self.id)
    }
}

/// Where a proposal stands.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum ProposalState {
    /// Not decided.
    #[default]
    Pending,
    /// Written to its target.
    Applied,
    /// Turned down.
    Rejected {
        /// Why.
        reason: String,
    },
}

/// Who may apply a proposal without a person. See the [module docs](self).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ReviewPolicy {
    /// A person decides.
    Manual,
    /// Apply when the patched program scores at least `min_delta` higher.
    AutoIfEvalDelta {
        /// The least improvement, in score units (0.02 is two points).
        min_delta: f64,
    },
    /// Apply when any source's id is listed.
    AutoIfTrusted {
        /// Trusted source ids.
        sources: Vec<String>,
    },
}

/// A review's verdict.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum GateDecision {
    /// May be applied.
    Apply,
    /// Must not be applied.
    Reject,
    /// A person has to decide.
    NeedsReview,
}

/// What a policy decided, and on what evidence.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Review {
    /// The policy.
    pub policy: ReviewPolicy,
    /// What it decided.
    pub decision: GateDecision,
    /// The unpatched program's score, for an eval gate.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub baseline: Option<f64>,
    /// The patched program's score, for an eval gate.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate: Option<f64>,
    /// Why, in words.
    pub detail: String,
}

impl Review {
    /// `candidate − baseline`, when both are known.
    pub fn delta(&self) -> Option<f64> {
        Some(self.candidate? - self.baseline?)
    }
}

impl ReviewPolicy {
    /// Decides without an evaluation: `manual` and an eval gate with no
    /// scores need review; `auto_if_trusted` applies when a source is
    /// trusted.
    pub fn review(&self, proposal: &Proposal) -> Review {
        let (decision, detail) = match self {
            ReviewPolicy::Manual => (GateDecision::NeedsReview, "manual review".to_owned()),
            ReviewPolicy::AutoIfEvalDelta { .. } => {
                (GateDecision::NeedsReview, "needs an evaluation".to_owned())
            }
            ReviewPolicy::AutoIfTrusted { sources } => {
                match proposal.provenance.iter().find(|s| sources.contains(&s.id)) {
                    Some(s) => (GateDecision::Apply, format!("trusted source {}", s.id)),
                    None => (GateDecision::NeedsReview, "no trusted source".to_owned()),
                }
            }
        };
        Review {
            policy: self.clone(),
            decision,
            baseline: None,
            candidate: None,
            detail,
        }
    }

    /// Decides from the scores of the program without (`baseline`) and
    /// with (`candidate`) the patch. Policies other than
    /// `auto_if_eval_delta` record the scores and need review.
    pub fn review_scores(&self, baseline: f64, candidate: f64) -> Review {
        let delta = candidate - baseline;
        let (decision, detail) = match self {
            ReviewPolicy::AutoIfEvalDelta { min_delta } => {
                if delta + DELTA_EPSILON >= *min_delta {
                    (
                        GateDecision::Apply,
                        format!("eval delta {delta:+.4} >= {min_delta}"),
                    )
                } else {
                    (
                        GateDecision::Reject,
                        format!("eval delta {delta:+.4} < {min_delta}"),
                    )
                }
            }
            _ => (
                GateDecision::NeedsReview,
                format!("eval delta {delta:+.4}; policy is not eval-gated"),
            ),
        };
        Review {
            policy: self.clone(),
            decision,
            baseline: Some(baseline),
            candidate: Some(candidate),
            detail,
        }
    }

    /// As [`review_scores`](Self::review_scores), from two reports.
    pub fn review_reports(&self, baseline: &Report, candidate: &Report) -> Review {
        self.review_scores(baseline.score(), candidate.score())
    }
}

/// Runs `devset` through the program without and with the patch and
/// reviews the scores under `policy`. The two programs are the caller's:
/// applying a patch to a running program is not this crate's business.
///
/// # Errors
///
/// As for [`Evaluator::run`].
pub async fn gate(
    policy: &ReviewPolicy,
    evaluator: &Evaluator,
    devset: &[Example],
    baseline: &dyn Program,
    candidate: &dyn Program,
) -> Result<Review, EvaluateError> {
    let before = evaluator.run(baseline, devset).await?;
    let after = evaluator.run(candidate, devset).await?;
    Ok(policy.review_reports(&before, &after))
}

/// Why a proposal could not be applied.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum ProposalError {
    /// It was rejected.
    #[error("proposal {id} was rejected: {reason}")]
    Rejected {
        /// The proposal.
        id: String,
        /// Why.
        reason: String,
    },
    /// Its last review did not say apply.
    #[error("proposal {0} has not been approved")]
    NotApproved(String),
    /// The patch does not fit the target (demos applied as text, or text as
    /// demos).
    #[error("proposal {0}: the patch does not fit this target")]
    WrongPatch(String),
}

/// A suggested change. See the [module docs](self).
///
/// # Examples
///
/// ```
/// use cosmos_llm_evaluate::proposal::{
///     Patch, Proposal, ProposalTarget, ReviewPolicy, SourceKind, SourceRef,
/// };
///
/// let mut p = Proposal::new(
///     ProposalTarget::Memory { id: "deploys".into() },
///     Patch::Append { text: "Deploys need a green CI run.".into() },
///     "the run waited on CI twice",
/// )
/// .with_source(SourceRef::new(SourceKind::Packet, "pk-1"));
///
/// p.decide(ReviewPolicy::Manual.review(&p));
/// p.approve();
/// let once = p.apply_text("Deploy from main.").unwrap();
/// let twice = p.apply_text(&once).unwrap();
/// assert_eq!(once, twice);
/// assert!(once.ends_with(&format!("Source packet: pk-1\nProposal: {}", p.id)));
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Proposal {
    /// [`PROPOSAL_V`].
    pub v: u32,
    /// Stable: by default a hash of the target and patch, so the same
    /// suggestion made twice is one proposal.
    pub id: String,
    /// What it changes.
    pub target: ProposalTarget,
    /// The change.
    pub patch: Patch,
    /// Why.
    pub rationale: String,
    /// Where the idea came from.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub provenance: Vec<SourceRef>,
    /// How sure the proposer is, `0.0..=1.0`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confidence: Option<f64>,
    /// Where it stands.
    #[serde(flatten)]
    pub state: ProposalState,
    /// The latest review.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review: Option<Review>,
}

fn content_id(target: &ProposalTarget, patch: &Patch) -> String {
    let body = serde_json::json!({"target": target, "patch": patch}).to_string();
    let id = cosmos_llm_observe::export::event_id("proposal", "proposal", &body);
    id[..16].to_owned()
}

impl Proposal {
    /// A pending proposal with a content-derived id.
    pub fn new(target: ProposalTarget, patch: Patch, rationale: impl Into<String>) -> Self {
        Self {
            v: PROPOSAL_V,
            id: content_id(&target, &patch),
            target,
            patch,
            rationale: rationale.into(),
            provenance: Vec::new(),
            confidence: None,
            state: ProposalState::Pending,
            review: None,
        }
    }

    /// Sets the id.
    #[must_use]
    pub fn with_id(mut self, id: impl Into<String>) -> Self {
        self.id = id.into();
        self
    }

    /// Adds a source, once.
    #[must_use]
    pub fn with_source(mut self, source: SourceRef) -> Self {
        if !self.provenance.contains(&source) {
            self.provenance.push(source);
        }
        self
    }

    /// Sets the confidence, clamped to `0.0..=1.0`.
    #[must_use]
    pub fn with_confidence(mut self, confidence: f64) -> Self {
        self.confidence = Some(confidence.clamp(0.0, 1.0));
        self
    }

    /// Records a review. A `reject` rejects the proposal with the review's
    /// detail; a decided proposal keeps its state.
    pub fn decide(&mut self, review: Review) -> GateDecision {
        let decision = review.decision;
        if self.state == ProposalState::Pending && decision == GateDecision::Reject {
            self.state = ProposalState::Rejected {
                reason: review.detail.clone(),
            };
        }
        self.review = Some(review);
        decision
    }

    /// A person approves: records a manual `apply` review.
    pub fn approve(&mut self) {
        self.decide(Review {
            policy: ReviewPolicy::Manual,
            decision: GateDecision::Apply,
            baseline: None,
            candidate: None,
            detail: "approved".to_owned(),
        });
    }

    /// A person rejects.
    pub fn reject(&mut self, reason: impl Into<String>) {
        if self.state == ProposalState::Pending {
            self.state = ProposalState::Rejected {
                reason: reason.into(),
            };
        }
    }

    /// The provenance lines this proposal writes: one per source, then
    /// `Proposal: <id>`.
    pub fn provenance_lines(&self) -> Vec<String> {
        let mut lines: Vec<String> = self.provenance.iter().map(SourceRef::line).collect();
        lines.push(format!("Proposal: {}", self.id));
        lines
    }

    fn check_applicable(&self) -> Result<(), ProposalError> {
        if let ProposalState::Rejected { reason } = &self.state {
            return Err(ProposalError::Rejected {
                id: self.id.clone(),
                reason: reason.clone(),
            });
        }
        if self.state == ProposalState::Applied {
            return Ok(());
        }
        match &self.review {
            Some(r) if r.decision == GateDecision::Apply => Ok(()),
            _ => Err(ProposalError::NotApproved(self.id.clone())),
        }
    }

    /// Applies a text patch to `current`, adding provenance lines that are
    /// not already there, and marks the proposal applied. When `current`
    /// already carries this proposal's `Proposal:` line it is returned
    /// unchanged.
    ///
    /// # Errors
    ///
    /// [`ProposalError`] when the proposal was rejected, not approved, or
    /// carries demos.
    pub fn apply_text(&mut self, current: &str) -> Result<String, ProposalError> {
        self.check_applicable()?;
        let marker = format!("Proposal: {}", self.id);
        if current.lines().any(|l| l == marker) {
            self.state = ProposalState::Applied;
            return Ok(current.to_owned());
        }
        let mut text = match &self.patch {
            Patch::Replace { text } => text.clone(),
            Patch::Append { text } if current.is_empty() => text.clone(),
            Patch::Append { text } => format!("{}\n{text}", current.trim_end_matches('\n')),
            Patch::Demos { .. } => return Err(ProposalError::WrongPatch(self.id.clone())),
        };
        let present: Vec<String> = text.lines().map(str::to_owned).collect();
        let fresh: Vec<String> = self
            .provenance_lines()
            .into_iter()
            .filter(|l| !present.contains(l))
            .collect();
        if !fresh.is_empty() {
            text = format!("{}\n\n{}", text.trim_end_matches('\n'), fresh.join("\n"));
        }
        self.state = ProposalState::Applied;
        Ok(text)
    }

    /// Applies a demos patch: adds each demo not already in `current`, and
    /// marks the proposal applied.
    ///
    /// # Errors
    ///
    /// As for [`apply_text`](Self::apply_text), and when the patch is text.
    pub fn apply_demos(&mut self, current: &[Values]) -> Result<Vec<Values>, ProposalError> {
        self.check_applicable()?;
        let Patch::Demos { demos } = &self.patch else {
            return Err(ProposalError::WrongPatch(self.id.clone()));
        };
        let mut out = current.to_vec();
        for d in demos {
            if !out.contains(d) {
                out.push(d.clone());
            }
        }
        self.state = ProposalState::Applied;
        Ok(out)
    }
}

/// The book format version.
pub const PROPOSAL_BOOK_V: u32 = 1;

/// Proposals by id: the data a store persists.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ProposalBook {
    /// [`PROPOSAL_BOOK_V`].
    pub v: u32,
    /// The proposals.
    pub proposals: BTreeMap<String, Proposal>,
}

impl Default for ProposalBook {
    fn default() -> Self {
        Self::new()
    }
}

impl ProposalBook {
    /// An empty book.
    pub fn new() -> Self {
        Self {
            v: PROPOSAL_BOOK_V,
            proposals: BTreeMap::new(),
        }
    }

    /// Adds a proposal. A pending proposal with the same id gains the new
    /// one's sources; a decided one is left alone. Returns whether the id
    /// was new.
    pub fn submit(&mut self, proposal: Proposal) -> bool {
        match self.proposals.get_mut(&proposal.id) {
            None => {
                self.proposals.insert(proposal.id.clone(), proposal);
                true
            }
            Some(existing) => {
                if existing.state == ProposalState::Pending {
                    for s in proposal.provenance {
                        if !existing.provenance.contains(&s) {
                            existing.provenance.push(s);
                        }
                    }
                }
                false
            }
        }
    }

    /// The proposal with `id`.
    pub fn get(&self, id: &str) -> Option<&Proposal> {
        self.proposals.get(id)
    }

    /// The proposal with `id`, to decide or apply.
    pub fn get_mut(&mut self, id: &str) -> Option<&mut Proposal> {
        self.proposals.get_mut(id)
    }

    /// Pending proposals, by id.
    pub fn pending(&self) -> impl Iterator<Item = &Proposal> {
        self.proposals
            .values()
            .filter(|p| p.state == ProposalState::Pending)
    }
}
