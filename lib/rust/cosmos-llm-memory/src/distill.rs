//! Distilling verified rules from user feedback (feature `extract`).
//!
//! Notes in the user's words ("the hero text was lorem ipsum again") become
//! rule drafts in the shape the self-check rubric reads: an assertion, a
//! `Check:` line, and how it is verified. Two passes run:
//!
//! - [`heuristic_rules`] always runs: one draft per note, no model.
//! - The model pass ([`signature`]) generalizes related notes into fewer
//!   rules, names the notes each rule covers, and lists the notes that are
//!   one-off tweaks ("make THIS button green") rather than durable
//!   preferences.
//!
//! [`merge`] puts the model's drafts first, drops a heuristic draft when a
//! model draft has the same normalized assertion or covers all its notes,
//! and [`RuleDistiller`] also drops heuristic drafts for one-off notes, rules
//! already in memory, and anything past the cap. When the model call fails
//! (an error, a refusal, a reply cut off at the token limit, a reply that
//! does not parse) the heuristic drafts are returned on their own, each
//! with source `heuristic`, and the failure is on the [`Distillation`].
//!
//! Nothing here writes memory. A rule binds every later reply through the
//! rubric, and feedback is noisy, so each draft becomes a
//! `cosmos_llm_evaluate::proposal::Proposal` ([`Distillation::proposals`])
//! for a `ReviewPolicy` to decide, and `crate::apply_proposal` writes the
//! approved ones.
//!
//! Notes are sent to the model as given. A `FeedbackLabel` reason is
//! unredacted, so mask it first if it may hold secrets.

use std::sync::Arc;

use cosmos_llm_adapter::JsonAdapter;
use cosmos_llm_evaluate::proposal::{Proposal, SourceKind, SourceRef};
use cosmos_llm_observe::{Feedback, Verdict};
use cosmos_llm_predict::{CallOptions, LanguageModel, Module, Predict, Usage};
use cosmos_llm_signature::{Field, Signature};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::entry::{MemoryEntry, MemoryKind, MemorySource};
use crate::extract::{cut, FailureKind, MAX_DESCRIPTION_CHARS, MAX_NAME_CHARS};
use crate::proposal::entry_proposal;
use crate::store::MemorySnapshot;

/// How many notes one distillation reads. Later notes are dropped.
pub const MAX_NOTES: usize = 24;

/// How many drafts one distillation returns.
pub const MAX_RULES: usize = 8;

/// The longest note sent, in characters.
pub const MAX_NOTE_CHARS: usize = 600;

/// The longest assertion kept, in characters.
pub const MAX_ASSERTION_CHARS: usize = 200;

/// `verified_by` when a draft gives none.
pub const DEFAULT_VERIFIED_BY: &str = "self-check scorecard";

/// The distillation format version.
pub const DISTILLATION_V: u32 = 1;

/// The signature's instructions.
pub const INSTRUCTIONS: &str = "\
You turn a user's feedback notes on an assistant's work into rules the assistant should verify \
its future output against.

Generalize: when several notes point at the same problem, write one rule that covers them. Each \
rule has an assertion (what must be true of future output), a check (how to tell, concretely, by \
looking at the output), and verified_by (what does the checking, such as \"self-check scorecard\" \
or \"lint\").

Some notes are one-off tweaks to a single artifact (\"make THIS button green\", \"move the logo \
left\"). They are not durable preferences: list their numbers under one_off and write no rule for \
them.

Do not repeat a rule that is already in the existing rules.";

/// One note of feedback, in the user's words.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct FeedbackNote {
    /// Where it came from, such as a `cosmos_llm_observe::Feedback` id; the
    /// provenance of every rule drawn from it.
    pub id: String,
    /// What the user said.
    pub text: String,
    /// Which way the score pointed, when the note came with one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verdict: Option<Verdict>,
}

impl FeedbackNote {
    /// A note with no verdict.
    pub fn new(id: impl Into<String>, text: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            text: text.into(),
            verdict: None,
        }
    }

    /// Sets the verdict.
    #[must_use]
    pub fn with_verdict(mut self, verdict: Verdict) -> Self {
        self.verdict = Some(verdict);
        self
    }

    /// The note in a score's reason, with the score's id and verdict, or
    /// `None` when there is no reason.
    pub fn from_feedback(feedback: &Feedback) -> Option<Self> {
        let reason = feedback.reason.as_deref().map(str::trim)?;
        (!reason.is_empty())
            .then(|| Self::new(feedback.id(), reason).with_verdict(feedback.verdict()))
    }
}

/// Which pass drafted a rule.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum DraftSource {
    /// One note, restated without a model.
    Heuristic,
    /// The model pass.
    Llm,
}

/// A rule drafted from feedback.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RuleDraft {
    /// What must be true of future output.
    pub assertion: String,
    /// How to tell.
    pub check: String,
    /// What does the checking.
    pub verified_by: String,
    /// Which pass drafted it.
    pub source: DraftSource,
    /// The ids of the notes it came from.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes: Vec<String>,
}

impl RuleDraft {
    /// A draft.
    pub fn new(
        assertion: impl Into<String>,
        check: impl Into<String>,
        verified_by: impl Into<String>,
        source: DraftSource,
    ) -> Self {
        Self {
            assertion: assertion.into(),
            check: check.into(),
            verified_by: verified_by.into(),
            source,
            notes: Vec::new(),
        }
    }

    /// Adds the ids of the notes it came from.
    #[must_use]
    pub fn from_notes<I, S>(mut self, ids: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        for id in ids {
            let id = id.into();
            if !self.notes.contains(&id) {
                self.notes.push(id);
            }
        }
        self
    }

    /// The normalized assertion two drafts must share to be the same rule:
    /// lowercase alphanumeric words joined by single spaces.
    pub fn key(&self) -> String {
        normalize(&self.assertion)
    }

    /// The entry body: `Assertion:`, `Check:` and `Verified by:` lines.
    pub fn body(&self) -> String {
        format!(
            "Assertion: {}\nCheck: {}\nVerified by: {}",
            self.assertion, self.check, self.verified_by
        )
    }

    /// The `rule` entry this draft becomes: the assertion as its name, the
    /// check as its description, [`body`](Self::body) as its body, and
    /// source `heuristic` or `llm`.
    pub fn to_entry(&self) -> MemoryEntry {
        let source = match self.source {
            DraftSource::Heuristic => MemorySource::Heuristic,
            DraftSource::Llm => MemorySource::Llm,
        };
        MemoryEntry::new(
            MemoryKind::Rule,
            cut(&self.assertion, MAX_NAME_CHARS),
            self.body(),
        )
        .with_description(cut(&self.check, MAX_DESCRIPTION_CHARS))
        .with_source(source)
    }

    /// A pending proposal to write [`to_entry`](Self::to_entry), with a
    /// `feedback` source per note.
    pub fn to_proposal(&self) -> Proposal {
        let source = match self.source {
            DraftSource::Heuristic => "heuristic",
            DraftSource::Llm => "llm",
        };
        let rationale = format!(
            "rule distilled from {} feedback note(s) ({source} pass)",
            self.notes.len()
        );
        self.notes
            .iter()
            .fold(entry_proposal(&self.to_entry(), rationale), |p, id| {
                p.with_source(SourceRef::new(SourceKind::Feedback, id.clone()))
            })
    }

    /// One element of the model's `rules`, read tolerantly, or `None`
    /// without an assertion. An object's keys match whatever their case and
    /// punctuation (`verified_by`, `verifiedBy`, `Verified by`); a string is
    /// read as `Assertion: / Check: / Verified by:` lines, its first line
    /// being the assertion when unlabelled. `notes` holds 1-based numbers
    /// into `notes`. A missing check restates the assertion; a missing
    /// `verified_by` is [`DEFAULT_VERIFIED_BY`].
    pub fn from_value(value: &Value, notes: &[FeedbackNote]) -> Option<Self> {
        let (assertion, check, verified_by, cited) = match value {
            Value::Object(obj) => {
                let mut fields = Map::new();
                for (k, v) in obj {
                    fields.insert(label(k), v.clone());
                }
                let text = |keys: &[&str]| {
                    keys.iter()
                        .find_map(|k| fields.get(*k).and_then(Value::as_str))
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned)
                };
                (
                    text(&["assertion", "rule", "statement"]),
                    text(&["check", "how", "test"]),
                    text(&["verifiedby", "verification", "verifier"]),
                    fields
                        .get("notes")
                        .or_else(|| fields.get("from"))
                        .map(numbers)
                        .unwrap_or_default(),
                )
            }
            Value::String(s) => {
                let (a, c, v) = parse_labelled(s);
                (a, c, v, Vec::new())
            }
            _ => return None,
        };
        let assertion = cut(&collapse(&assertion?), MAX_ASSERTION_CHARS);
        if assertion.is_empty() {
            return None;
        }
        let check = check.unwrap_or_else(|| default_check(&assertion));
        let verified_by = verified_by.unwrap_or_else(|| DEFAULT_VERIFIED_BY.to_owned());
        let ids = cited
            .into_iter()
            .filter_map(|n| n.checked_sub(1).and_then(|i| notes.get(i)))
            .map(|n| n.id.clone());
        Some(
            Self::new(
                assertion,
                collapse(&check),
                collapse(&verified_by),
                DraftSource::Llm,
            )
            .from_notes(ids),
        )
    }
}

fn default_check(assertion: &str) -> String {
    format!("Verify future artifacts satisfy: {assertion}")
}

/// `Verified by` → `verifiedby`.
fn label(k: &str) -> String {
    k.chars()
        .filter(char::is_ascii_alphanumeric)
        .collect::<String>()
        .to_ascii_lowercase()
}

/// Note numbers from `[1, "2", "#3"]` or `"1, 2"`.
fn numbers(v: &Value) -> Vec<usize> {
    let one = |v: &Value| match v {
        Value::Number(n) => n.as_u64().map(|n| n as usize),
        Value::String(s) => s.trim().trim_start_matches('#').parse().ok(),
        _ => None,
    };
    match v {
        Value::Array(items) => items.iter().filter_map(one).collect(),
        Value::String(s) => s
            .split([',', ' '])
            .filter_map(|p| one(&Value::String(p.into())))
            .collect(),
        other => one(other).into_iter().collect(),
    }
}

/// `Assertion: / Check: / Verified by:` lines, with or without bullets and
/// bold markers.
fn parse_labelled(s: &str) -> (Option<String>, Option<String>, Option<String>) {
    let (mut a, mut c, mut v) = (None, None, None);
    let mut first = None;
    for line in s.lines() {
        let l = line
            .trim()
            .trim_start_matches(['-', '*', '•'])
            .trim()
            .replace("**", "");
        if l.is_empty() {
            continue;
        }
        let Some((key, rest)) = l.split_once(':') else {
            first.get_or_insert(l.clone());
            continue;
        };
        let rest = rest.trim().to_owned();
        match label(key).as_str() {
            "assertion" | "rule" => a = Some(rest),
            "check" => c = Some(rest),
            "verifiedby" | "verification" => v = Some(rest),
            _ => {
                first.get_or_insert(l.clone());
            }
        }
    }
    (a.or(first), c, v)
}

fn collapse(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn normalize(s: &str) -> String {
    s.to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

/// The heuristic pass: one draft per non-empty note, its whitespace
/// collapsed and cut to [`MAX_ASSERTION_CHARS`] as the assertion, with the
/// check "Verify future artifacts satisfy: …", source `heuristic`. Notes
/// that restate an earlier one (the same normalized text) add their id to
/// its draft.
///
/// ```
/// use cosmos_llm_memory::distill::{heuristic_rules, DraftSource, FeedbackNote};
///
/// let drafts = heuristic_rules(&[FeedbackNote::new("n1", "No lorem ipsum in hero text.")]);
/// assert_eq!(drafts[0].check, "Verify future artifacts satisfy: No lorem ipsum in hero text.");
/// assert_eq!(drafts[0].source, DraftSource::Heuristic);
/// assert_eq!(drafts[0].notes, ["n1"]);
/// ```
pub fn heuristic_rules(notes: &[FeedbackNote]) -> Vec<RuleDraft> {
    let mut out: Vec<RuleDraft> = Vec::new();
    for note in notes {
        let assertion = cut(&collapse(&note.text), MAX_ASSERTION_CHARS);
        if assertion.is_empty() {
            continue;
        }
        let draft = RuleDraft::new(
            assertion.clone(),
            default_check(&assertion),
            DEFAULT_VERIFIED_BY,
            DraftSource::Heuristic,
        )
        .from_notes([note.id.clone()]);
        match out.iter_mut().find(|d| d.key() == draft.key()) {
            Some(d) => {
                if !d.notes.contains(&note.id) {
                    d.notes.push(note.id.clone());
                }
            }
            None => out.push(draft),
        }
    }
    out
}

/// The model's drafts first, without repeats, then each heuristic draft
/// that no model draft beats. A model draft beats a heuristic one when
/// their normalized assertions match, or when it cites every note the
/// heuristic draft came from.
pub fn merge(llm: Vec<RuleDraft>, heuristic: Vec<RuleDraft>) -> Vec<RuleDraft> {
    let mut out: Vec<RuleDraft> = Vec::new();
    for d in llm {
        if !out.iter().any(|o| o.key() == d.key()) {
            out.push(d);
        }
    }
    let cited: Vec<&String> = out.iter().flat_map(|d| &d.notes).collect();
    let mut rest: Vec<RuleDraft> = Vec::new();
    for d in heuristic {
        let covered = !d.notes.is_empty() && d.notes.iter().all(|n| cited.contains(&n));
        if covered || out.iter().chain(&rest).any(|o| o.key() == d.key()) {
            continue;
        }
        rest.push(d);
    }
    out.extend(rest);
    out
}

/// The `DistillRules` signature: `existing_rules, notes -> rules, one_off`.
pub fn signature() -> Signature {
    Signature::builder()
        .instructions(INSTRUCTIONS)
        .field(
            Field::input("existing_rules")
                .desc("Rules already in memory, one per line, or (none)."),
        )
        .field(Field::input("notes").desc("The feedback notes, numbered from 1."))
        .field(Field::output("rules").ty("array").desc(
            "The rules, each an object {\"assertion\": \"...\", \"check\": \"...\", \
             \"verified_by\": \"...\", \"notes\": [numbers of the notes it covers]}. \
             An empty array when no note calls for a rule.",
        ))
        .field(
            Field::output("one_off")
                .ty("array")
                .desc("Numbers of the notes that are one-off tweaks, or an empty array."),
        )
        .build()
        .expect("the distillation signature is valid")
}

/// How the model pass went.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum ModelPass {
    /// It was not run: no notes, or a heuristic-only distiller.
    Skipped,
    /// It answered.
    Succeeded {
        /// Drafts it returned that parsed.
        drafts: usize,
        /// Elements of `rules` that did not parse.
        #[serde(default)]
        invalid: usize,
    },
    /// It failed; the heuristic drafts stand alone.
    Failed {
        /// What failed.
        failure: FailureKind,
        /// The error, as text.
        message: String,
    },
}

/// What one distillation produced.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Distillation {
    /// [`DISTILLATION_V`].
    pub v: u32,
    /// The drafts, model drafts first, at most the cap.
    pub drafts: Vec<RuleDraft>,
    /// How the model pass went.
    pub model: ModelPass,
    /// What the model call cost, when made and reported.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<Usage>,
    /// Ids of notes past [`MAX_NOTES`], not read.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes_dropped: Vec<String>,
    /// Ids of notes the model called one-off tweaks.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub one_off: Vec<String>,
    /// Drafts dropped because memory already has the rule.
    #[serde(default)]
    pub known: usize,
    /// Drafts dropped past the cap.
    #[serde(default)]
    pub over_cap: usize,
}

impl Distillation {
    /// Every draft as a pending proposal. See [`RuleDraft::to_proposal`].
    pub fn proposals(&self) -> Vec<Proposal> {
        self.drafts.iter().map(RuleDraft::to_proposal).collect()
    }
}

/// Distills rule drafts from feedback notes. See the [module docs](self).
///
/// ```
/// # tokio_test::block_on(async {
/// use cosmos_llm_memory::distill::{FeedbackNote, ModelPass, RuleDistiller};
/// use cosmos_llm_memory::MemorySnapshot;
///
/// let notes = [FeedbackNote::new("n1", "Never ship lorem ipsum.")];
/// let d = RuleDistiller::heuristic_only().distill(&MemorySnapshot::default(), &notes).await;
/// assert_eq!(d.model, ModelPass::Skipped);
/// assert_eq!(d.proposals().len(), 1);
/// # })
/// ```
pub struct RuleDistiller {
    predictor: Option<Arc<dyn Module>>,
    options: CallOptions,
    cap: usize,
    max_notes: usize,
}

impl std::fmt::Debug for RuleDistiller {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RuleDistiller")
            .field("model", &self.predictor.is_some())
            .field("cap", &self.cap)
            .field("max_notes", &self.max_notes)
            .finish_non_exhaustive()
    }
}

impl RuleDistiller {
    /// Asks `model` through [`signature`] with the JSON adapter.
    pub fn new(model: Arc<dyn LanguageModel>) -> Self {
        Self::with_predictor(Arc::new(
            Predict::new(signature(), model).adapter(Arc::new(JsonAdapter::new())),
        ))
    }

    /// Any module taking [`signature`]'s inputs and returning `rules` (and
    /// optionally `one_off`).
    pub fn with_predictor(predictor: Arc<dyn Module>) -> Self {
        Self {
            predictor: Some(predictor),
            options: CallOptions::default(),
            cap: MAX_RULES,
            max_notes: MAX_NOTES,
        }
    }

    /// The heuristic pass alone.
    pub fn heuristic_only() -> Self {
        Self {
            predictor: None,
            options: CallOptions::default(),
            cap: MAX_RULES,
            max_notes: MAX_NOTES,
        }
    }

    /// Sets how many drafts are returned.
    #[must_use]
    pub fn cap(mut self, cap: usize) -> Self {
        self.cap = cap;
        self
    }

    /// Sets how many notes are read.
    #[must_use]
    pub fn max_notes(mut self, n: usize) -> Self {
        self.max_notes = n;
        self
    }

    /// Sets per-call options for the model.
    #[must_use]
    pub fn options(mut self, options: CallOptions) -> Self {
        self.options = options;
        self
    }

    /// Distills `notes` against the rules in `existing`. Never fails: a
    /// model failure is [`ModelPass::Failed`] beside the heuristic drafts.
    pub async fn distill(&self, existing: &MemorySnapshot, notes: &[FeedbackNote]) -> Distillation {
        let notes_dropped = notes
            .iter()
            .skip(self.max_notes)
            .map(|n| n.id.clone())
            .collect();
        let notes: Vec<FeedbackNote> = notes
            .iter()
            .take(self.max_notes)
            .filter(|n| !n.text.trim().is_empty())
            .cloned()
            .collect();
        let mut out = Distillation {
            v: DISTILLATION_V,
            drafts: Vec::new(),
            model: ModelPass::Skipped,
            usage: None,
            notes_dropped,
            one_off: Vec::new(),
            known: 0,
            over_cap: 0,
        };
        if notes.is_empty() {
            return out;
        }
        let mut heuristic = heuristic_rules(&notes);
        let rules: Vec<&MemoryEntry> = existing
            .entries
            .iter()
            .filter(|e| e.kind == MemoryKind::Rule)
            .collect();

        let mut llm = Vec::new();
        if let Some(predictor) = &self.predictor {
            let mut inputs = Map::new();
            let listed: Vec<String> = rules.iter().map(|e| format!("- {}", e.name)).collect();
            inputs.insert(
                "existing_rules".into(),
                Value::String(if listed.is_empty() {
                    "(none)".into()
                } else {
                    listed.join("\n")
                }),
            );
            inputs.insert("notes".into(), Value::String(numbered(&notes)));
            match predictor.forward(&inputs, &self.options).await {
                Err(e) => {
                    out.model = ModelPass::Failed {
                        failure: FailureKind::of(&e),
                        message: e.to_string(),
                    };
                }
                Ok(p) => {
                    out.usage = p.usage.clone();
                    match p.get("rules") {
                        Some(Value::Array(items)) => {
                            llm = items
                                .iter()
                                .filter_map(|v| RuleDraft::from_value(v, &notes))
                                .collect();
                            out.model = ModelPass::Succeeded {
                                drafts: llm.len(),
                                invalid: items.len() - llm.len(),
                            };
                        }
                        Some(Value::Null) | None => {
                            out.model = ModelPass::Succeeded {
                                drafts: 0,
                                invalid: 0,
                            };
                        }
                        Some(other) => {
                            out.model = ModelPass::Failed {
                                failure: FailureKind::Parse,
                                message: format!("rules is not an array: {other}"),
                            };
                        }
                    }
                    if matches!(out.model, ModelPass::Succeeded { .. }) {
                        let cited = p.get("one_off").map(numbers).unwrap_or_default();
                        for n in cited {
                            if let Some(note) = n.checked_sub(1).and_then(|i| notes.get(i)) {
                                if !out.one_off.contains(&note.id) {
                                    out.one_off.push(note.id.clone());
                                }
                            }
                        }
                    }
                }
            }
        }
        // A note the model called one-off gets no heuristic rule either.
        heuristic.retain(|d| !d.notes.iter().all(|n| out.one_off.contains(n)));

        let known: Vec<String> = rules.iter().map(|e| normalize(&e.name)).collect();
        let mut drafts = merge(llm, heuristic);
        let before = drafts.len();
        drafts.retain(|d| !known.contains(&normalize(&cut(&d.assertion, MAX_NAME_CHARS))));
        out.known = before - drafts.len();
        if drafts.len() > self.cap {
            out.over_cap = drafts.len() - self.cap;
            drafts.truncate(self.cap);
        }
        out.drafts = drafts;
        out
    }
}

fn numbered(notes: &[FeedbackNote]) -> String {
    notes
        .iter()
        .enumerate()
        .map(|(i, n)| {
            let verdict = match n.verdict {
                Some(Verdict::Negative) => " [negative]",
                Some(Verdict::Positive) => " [positive]",
                _ => "",
            };
            format!(
                "{}.{verdict} {}",
                i + 1,
                cut(&collapse(&n.text), MAX_NOTE_CHARS)
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}
