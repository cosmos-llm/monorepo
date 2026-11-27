//! A judge-panel critique loop, and the host side of a one-call critique
//! transcript.
//!
//! Two ways to run a panel:
//!
//! - **One call per judge.** [`Critique`] wraps an author module. Each round
//!   it runs the author, then every judge module concurrently, lowers their
//!   predictions into [`Judgment`]s, and lets the
//!   [`Panel`] decide. Must-fix items and notes go back to the author as
//!   the next round's feedback.
//! - **One combined call.** A model plays the whole panel in a single tagged
//!   reply. [`critique_grammar`] is the format, and [`parse_transcript`]
//!   reads it with the streaming tagged parser, then re-scores every round
//!   on the host: the model's own composites and ship decision are checked,
//!   never trusted.
//!
//! The panel, its decisions, and the report are data from
//! `cosmos_llm_evaluate::panel`.

use std::collections::BTreeMap;
use std::sync::Arc;

use futures_util::future::{join_all, BoxFuture};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use cosmos_llm_adapter::tagged::{
    AttrRef, AttrSpec, AttrType, ParserWarning, TagSpec, TaggedEvent, TaggedGrammar,
    TaggedParseError, TaggedStreamParser,
};
use cosmos_llm_evaluate::panel::{CritiqueReport, Judgment, Panel, PanelWarning, Round};
use cosmos_llm_signature::{Field, Signature};

use crate::error::PredictError;
use crate::model::{CallOptions, Usage};
use crate::module::Module;
use crate::prediction::Prediction;
use crate::refine::{DRAFT_FIELD, FEEDBACK_FIELD};

/// The judge input holding the draft under review.
pub const CANDIDATE_FIELD: &str = "candidate";

/// A signature for a judge module: the draft, the judge's role, rubric,
/// dimensions and scale in; a score, must-fix items, notes and optional
/// per-dimension scores out. These are the fields [`Critique`] fills and
/// [`Judgment::from_values`] reads.
///
/// # Panics
///
/// Never: the signature is fixed and uses built-in types.
pub fn judge_signature() -> Signature {
    Signature::builder()
        .instructions(
            "You are one judge on a review panel, seated as `role`. Review the candidate \
             against your rubric. Score it from 0 to `scale`. List under must_fix only \
             problems that must be fixed before it ships, one per item; leave it empty if \
             there are none. Do not repeat other judges' points.",
        )
        .input(CANDIDATE_FIELD, "string")
        .input("role", "string")
        .input("rubric", "string")
        .field(Field::input("dimensions").ty("array").of("string"))
        .input("scale", "number")
        .output("score", "number")
        .field(Field::output("must_fix").ty("array").of("string"))
        .output("notes", "string")
        .field(
            Field::output("dims")
                .ty("object")
                .optional()
                .desc("A score per dimension, keyed by name."),
        )
        .build()
        .expect("the judge signature is valid")
}

/// What a [`Critique`] run produced.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct CritiqueResult {
    /// The chosen round's draft, or `None` when the run failed.
    pub prediction: Option<Prediction>,
    /// Every round's draft, in order.
    pub drafts: Vec<Prediction>,
    /// The rounds, the status and the chosen round.
    pub report: CritiqueReport,
}

/// Runs an author, a judge panel, and revisions until the panel ships a
/// draft or the rounds run out.
///
/// Each round:
///
/// 1. The author runs on the inputs. From round 2 it also gets the
///    panel's [`revision_message`](Panel::revision_message) under
///    [`FEEDBACK_FIELD`] and its previous draft under [`DRAFT_FIELD`];
///    build its signature with [`repair_inputs`](crate::repair_inputs) so
///    it sees them.
/// 2. Every judge runs concurrently on the inputs plus [`CANDIDATE_FIELD`],
///    `role`, `rubric`, `dimensions`, `scale` and `round` (see
///    [`judge_signature`]).
/// 3. Each judge's prediction is lowered with [`Judgment::from_values`]. A
///    judge whose call fails, including a reply cut off at the token limit or
///    refused, gives no verdict: it is left out of the round with a
///    [`PanelWarning::JudgeFailed`], and the composite is re-normalized over
///    the rest. It is never scored as zero, and never as a pass.
/// 4. The panel closes the round and decides.
///
/// A failing author ends the run: in round 1 as an error, later with the
/// rounds closed so far, `stopped` set, and the fallback applied.
///
/// As a [`Module`], it returns the chosen draft with `meta.critique` holding
/// the [`CritiqueReport`] and usage summed over every call; a run that
/// fails is [`PredictError::NotConverged`]. Put `meta.critique` in a
/// program's output to score it with
/// `cosmos_llm_evaluate::metrics::critique_composite` and
/// `critique_no_blockers`.
pub struct Critique<A> {
    author: A,
    panel: Panel,
    judges: Vec<(String, Arc<dyn Module>)>,
    field: String,
}

impl<A: Module> Critique<A> {
    /// A critique of `author`'s `field` output by `panel`. Add judges with
    /// [`Critique::judge`].
    ///
    /// # Errors
    ///
    /// Returns [`PredictError::Config`] when the panel does not validate.
    pub fn new(author: A, panel: Panel, field: impl Into<String>) -> Result<Self, PredictError> {
        panel
            .validate()
            .map_err(|e| PredictError::Config(e.to_string()))?;
        Ok(Self {
            author,
            panel,
            judges: Vec::new(),
            field: field.into(),
        })
    }

    /// Seats `module` as the judge for `role`.
    ///
    /// # Errors
    ///
    /// Returns [`PredictError::Config`] when `role` is not on the panel or
    /// already has a judge.
    pub fn judge(
        mut self,
        role: impl Into<String>,
        module: impl Module + 'static,
    ) -> Result<Self, PredictError> {
        let role = role.into();
        if self.panel.judge(&role).is_none() {
            return Err(PredictError::Config(format!(
                "role '{role}' is not on the panel"
            )));
        }
        if self.judges.iter().any(|(r, _)| *r == role) {
            return Err(PredictError::Config(format!(
                "role '{role}' already has a judge"
            )));
        }
        self.judges.push((role, Arc::new(module)));
        Ok(self)
    }

    /// The panel.
    pub fn panel(&self) -> &Panel {
        &self.panel
    }

    /// Runs the loop.
    ///
    /// # Errors
    ///
    /// Returns [`PredictError::Config`] when no judge has a positive weight,
    /// or the author's error when its first call fails.
    pub async fn run(
        &self,
        inputs: &Map<String, Value>,
        options: &CallOptions,
    ) -> Result<CritiqueResult, PredictError> {
        let weighted = self.judges.iter().any(|(role, _)| {
            self.panel
                .judge(role)
                .is_some_and(|judge| judge.weight > 0.0)
        });
        if !weighted {
            return Err(PredictError::Config(
                "Critique needs a judge for at least one seat with a positive weight".to_owned(),
            ));
        }

        let mut rounds: Vec<Round> = Vec::new();
        let mut drafts: Vec<Prediction> = Vec::new();
        let mut usage: Option<Usage> = None;
        let mut stopped = None;
        let mut feedback: Option<(String, String)> = None;

        for n in 1..=self.panel.max_rounds {
            let mut author_inputs = inputs.clone();
            if let Some((message, draft)) = &feedback {
                author_inputs.insert(FEEDBACK_FIELD.to_owned(), json!(message));
                author_inputs.insert(DRAFT_FIELD.to_owned(), json!(draft));
            }
            let draft = match self.author.forward(&author_inputs, options).await {
                Ok(draft) => draft,
                Err(e) if n == 1 => return Err(e),
                Err(e) => {
                    stopped = Some(format!("the author failed in round {n}: {e}"));
                    break;
                }
            };
            add_usage(&mut usage, draft.usage.as_ref());
            let candidate = match draft.fetch(&self.field)? {
                Value::String(text) => text.clone(),
                other => other.to_string(),
            };

            let (judgments, warnings) = self
                .judge_round(n, inputs, &candidate, options, &mut usage)
                .await;
            let round = self.panel.close_round_with(n, judgments, warnings);
            let revise = round.decision == cosmos_llm_evaluate::panel::Decision::Revise;
            if revise {
                feedback = Some((self.panel.revision_message(&round), candidate));
            }
            rounds.push(round);
            drafts.push(draft);
            if !revise {
                break;
            }
        }

        let report = self.panel.conclude(rounds, stopped);
        let prediction = report.chosen.map(|n| {
            let mut chosen = drafts[(n - 1) as usize].clone();
            chosen.usage = usage.clone();
            chosen.meta.insert(
                "critique".to_owned(),
                serde_json::to_value(&report).unwrap_or(Value::Null),
            );
            chosen
        });
        Ok(CritiqueResult {
            prediction,
            drafts,
            report,
        })
    }

    async fn judge_round(
        &self,
        n: u32,
        inputs: &Map<String, Value>,
        candidate: &str,
        options: &CallOptions,
        usage: &mut Option<Usage>,
    ) -> (Vec<Judgment>, Vec<PanelWarning>) {
        let requests: Vec<(&str, Map<String, Value>)> = self
            .judges
            .iter()
            .map(|(role, _)| {
                let spec = self.panel.judge(role).expect("checked when seated");
                let mut judge_inputs = inputs.clone();
                judge_inputs.insert(CANDIDATE_FIELD.to_owned(), json!(candidate));
                judge_inputs.insert("role".to_owned(), json!(role));
                judge_inputs.insert("rubric".to_owned(), json!(spec.rubric));
                judge_inputs.insert("dimensions".to_owned(), json!(spec.dimensions));
                judge_inputs.insert("scale".to_owned(), json!(self.panel.scale));
                judge_inputs.insert("round".to_owned(), json!(n));
                (role.as_str(), judge_inputs)
            })
            .collect();
        let calls = self
            .judges
            .iter()
            .zip(&requests)
            .map(|((_, module), (_, judge_inputs))| module.forward(judge_inputs, options));
        let replies = join_all(calls).await;

        let mut judgments = Vec::new();
        let mut warnings = Vec::new();
        for ((role, _), reply) in requests.iter().zip(replies) {
            let failed = |reason: String| PanelWarning::JudgeFailed {
                role: (*role).to_owned(),
                reason,
            };
            match reply {
                Ok(prediction) => {
                    add_usage(usage, prediction.usage.as_ref());
                    match Judgment::from_values(*role, &prediction.values) {
                        Ok(judgment) => judgments.push(judgment),
                        Err(e) => warnings.push(failed(e.to_string())),
                    }
                }
                Err(e) => warnings.push(failed(e.to_string())),
            }
        }
        (judgments, warnings)
    }
}

fn add_usage(total: &mut Option<Usage>, usage: Option<&Usage>) {
    if let Some(usage) = usage {
        *total = Some(
            total
                .take()
                .map_or_else(|| usage.clone(), |t| t.plus(usage)),
        );
    }
}

impl<A: Module> Module for Critique<A> {
    fn forward<'a>(
        &'a self,
        inputs: &'a Map<String, Value>,
        options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Prediction, PredictError>> {
        Box::pin(async move {
            let result = self.run(inputs, options).await?;
            result.prediction.ok_or_else(|| PredictError::NotConverged {
                rounds: result.report.rounds.len(),
                best: result
                    .report
                    .rounds
                    .iter()
                    .filter_map(|r| r.composite)
                    .fold(None, |best: Option<f64>, c| {
                        Some(best.map_or(c, |b| b.max(c)))
                    }),
            })
        })
    }
}

/// The tagged format for a one-call critique run by `panel`.
///
/// `<CRITIQUE_RUN scale=…>` holds `<ROUND n=…>` blocks and at most one
/// `<SHIP>`. A round holds `<PANELIST role=… score=…>` blocks, with `<DIM
/// name=… score=…>`, `<MUST_FIX>`, `<NOTES>` and a raw `<ARTIFACT
/// mime=…>` inside, and ends with `<ROUND_END n=… composite=…
/// decision=…>`. Roles are the panel's; scores are capped by the run's
/// declared `scale`. This is the open-design critique v1 format.
pub fn critique_grammar(panel: &Panel) -> TaggedGrammar {
    let scaled = || AttrType::scaled(Some(0.0), AttrRef::new("CRITIQUE_RUN", "scale"));
    let ordinal = || AttrType::integer(Some(1), None);
    let count = || AttrType::integer(Some(0), None);
    let roles = panel.judges.iter().map(|j| j.role.clone());
    TaggedGrammar::new(["CRITIQUE_RUN"])
        .with_required_top("CRITIQUE_RUN")
        .with_max_tag_bytes(512)
        .with_tag(
            TagSpec::children("CRITIQUE_RUN", ["ROUND", "SHIP"])
                .with_attr(AttrSpec::new("version", ordinal()))
                .with_attr(AttrSpec::new("maxRounds", ordinal()))
                .with_attr(AttrSpec::new("threshold", scaled()))
                .with_attr(AttrSpec::new("scale", AttrType::number(Some(1.0), None)).required())
                .with_max_count(1),
        )
        .with_tag(
            TagSpec::children("ROUND", ["PANELIST", "ROUND_END"])
                .with_attr(AttrSpec::new("n", ordinal()).required()),
        )
        .with_tag(
            TagSpec::children("PANELIST", ["NOTES", "ARTIFACT", "DIM", "MUST_FIX"])
                .with_attr(AttrSpec::new("role", AttrType::one_of(roles)).required())
                .with_attr(AttrSpec::new("score", scaled()))
                .with_attr(AttrSpec::new("must_fix", count())),
        )
        .with_tag(TagSpec::text("NOTES"))
        .with_tag(
            TagSpec::text("DIM")
                .with_attr(AttrSpec::new("name", AttrType::String).required())
                .with_attr(AttrSpec::new("score", scaled()).required()),
        )
        .with_tag(TagSpec::text("MUST_FIX"))
        .with_tag(
            TagSpec::raw("ARTIFACT")
                .with_attr(AttrSpec::new("mime", AttrType::String).required())
                .non_empty(),
        )
        .with_tag(
            TagSpec::children("ROUND_END", ["REASON"])
                .with_attr(AttrSpec::new("n", ordinal()).required())
                .with_attr(AttrSpec::new("composite", scaled()))
                .with_attr(AttrSpec::new("must_fix", count()))
                .with_attr(
                    AttrSpec::new("decision", AttrType::one_of(["continue", "ship"])).required(),
                )
                .with_max_bytes(4096),
        )
        .with_tag(TagSpec::text("REASON"))
        .with_tag(
            TagSpec::children("SHIP", ["ARTIFACT", "SUMMARY"])
                .with_attr(AttrSpec::new("round", ordinal()))
                .with_attr(AttrSpec::new("composite", scaled()))
                .with_attr(AttrSpec::new(
                    "status",
                    AttrType::one_of(["shipped", "below_threshold", "timed_out", "interrupted"]),
                ))
                .with_required_child("ARTIFACT")
                .with_requires("ROUND_END")
                .with_max_count(1),
        )
        .with_tag(TagSpec::text("SUMMARY"))
}

/// A ship claim the host accepted: it names a round the host closed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ShipClaim {
    /// The round it claims to ship.
    pub round: u32,
    /// The composite it claimed, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub composite: Option<f64>,
    /// The shipped artifact.
    pub artifact: String,
    /// The model's summary.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub summary: String,
}

/// A one-call critique transcript, re-scored by the host.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Transcript {
    /// The rounds as the host scored and decided them. A claimed composite
    /// that is off is a [`PanelWarning::CompositeMismatch`] on its round.
    pub report: CritiqueReport,
    /// The last artifact a panelist emitted in each closed round.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub artifacts: BTreeMap<u32, String>,
    /// The model's ship block, when it named a closed round.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ship: Option<ShipClaim>,
    /// Problems the host found outside any closed round, such as a ship
    /// claim for a round that never closed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<PanelWarning>,
    /// The parser's soft warnings, as it reported them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub parser_warnings: Vec<ParserWarning>,
}

impl Transcript {
    /// The artifact for the round the host chose: the ship block's when it
    /// shipped that round, else the round's last panelist artifact.
    pub fn final_artifact(&self) -> Option<&str> {
        let n = self.report.chosen?;
        match &self.ship {
            Some(ship) if ship.round == n => Some(&ship.artifact),
            _ => self.artifacts.get(&n).map(String::as_str),
        }
    }
}

/// Parses a one-call critique reply with [`critique_grammar`] and lowers it
/// with [`lower_transcript`].
///
/// # Errors
///
/// Returns the parser's [`TaggedParseError`] for a reply that breaks the
/// format's structure.
pub fn parse_transcript(panel: &Panel, reply: &str) -> Result<Transcript, TaggedParseError> {
    let events = TaggedStreamParser::parse_str(critique_grammar(panel), reply)?;
    Ok(lower_transcript(panel, &events))
}

struct OpenRound {
    n: u32,
    judgments: Vec<Judgment>,
    artifact: Option<String>,
    claimed: Option<f64>,
    warnings: Vec<PanelWarning>,
}

#[derive(Default)]
struct OpenShip {
    round: u32,
    composite: Option<f64>,
    artifact: Option<String>,
    summary: String,
}

/// Lowers parsed critique events into rounds the host scores itself.
///
/// - A round counts only once its `ROUND_END` closes it. A `ROUND` whose
///   number was already used is ignored whole, so a late or repeated block
///   cannot change a closed round.
/// - The host computes every composite and decision with `panel`. A
///   `ROUND_END` or `SHIP` composite more than
///   [`MISMATCH_TOLERANCE`](cosmos_llm_evaluate::panel::MISMATCH_TOLERANCE)
///   off is a [`PanelWarning::CompositeMismatch`].
/// - A `SHIP` for a round that never closed is dropped with
///   [`PanelWarning::RoundNotOpen`]. Whether anything ships is the host's
///   decision, made by [`Panel::conclude`], whatever the model claimed.
pub fn lower_transcript(panel: &Panel, events: &[TaggedEvent]) -> Transcript {
    let mut closed: Vec<Round> = Vec::new();
    let mut artifacts = BTreeMap::new();
    let mut warnings = Vec::new();
    let mut parser_warnings = Vec::new();
    let mut used: Vec<u32> = Vec::new();
    let mut round: Option<OpenRound> = None;
    let mut ignoring = false;
    let mut panelist: Option<Judgment> = None;
    let mut ship: Option<OpenShip> = None;
    let mut accepted: Option<ShipClaim> = None;

    for event in events {
        match event {
            TaggedEvent::Warning(w) => parser_warnings.push(w.clone()),
            TaggedEvent::Open { tag, attrs, .. } => match tag.as_str() {
                "ROUND" => {
                    let n = u32_attr(attrs, "n").unwrap_or(0);
                    if used.contains(&n) {
                        warnings.push(PanelWarning::RoundNotOpen { round: n });
                        ignoring = true;
                    } else {
                        used.push(n);
                        ignoring = false;
                        round = Some(OpenRound {
                            n,
                            judgments: Vec::new(),
                            artifact: None,
                            claimed: None,
                            warnings: Vec::new(),
                        });
                    }
                }
                "PANELIST" if !ignoring => {
                    let role = attrs.get("role").and_then(Value::as_str).unwrap_or("");
                    let mut judgment = Judgment::new(role);
                    judgment.score = attrs.get("score").and_then(Value::as_f64);
                    panelist = Some(judgment);
                }
                "ROUND_END" if !ignoring => {
                    if let Some(open) = round.as_mut() {
                        open.claimed = attrs.get("composite").and_then(Value::as_f64);
                        if u32_attr(attrs, "n") != Some(open.n) {
                            open.warnings.push(PanelWarning::RoundNotOpen {
                                round: u32_attr(attrs, "n").unwrap_or(0),
                            });
                        }
                    }
                }
                "SHIP" => {
                    ship = Some(OpenShip {
                        round: u32_attr(attrs, "round")
                            .or_else(|| closed.last().map(|r| r.n))
                            .unwrap_or(0),
                        composite: attrs.get("composite").and_then(Value::as_f64),
                        ..OpenShip::default()
                    });
                }
                _ => {}
            },
            TaggedEvent::Body { tag, body, .. } if tag == "ARTIFACT" => {
                if let Some(open) = ship.as_mut() {
                    open.artifact = Some(body.clone());
                } else if !ignoring && panelist.is_some() {
                    if let Some(open) = round.as_mut() {
                        open.artifact = Some(body.clone());
                    }
                }
            }
            TaggedEvent::Close {
                tag, attrs, text, ..
            } => {
                let text = text.as_deref().unwrap_or("").trim();
                match tag.as_str() {
                    "DIM" | "MUST_FIX" | "NOTES" if !ignoring => {
                        let Some(judgment) = panelist.as_mut() else {
                            continue;
                        };
                        match tag.as_str() {
                            "DIM" => {
                                let name = attrs.get("name").and_then(Value::as_str);
                                let score = attrs.get("score").and_then(Value::as_f64);
                                if let (Some(name), Some(score)) = (name, score) {
                                    judgment.dims.insert(name.to_owned(), score);
                                }
                            }
                            "MUST_FIX" if !text.is_empty() => {
                                judgment.must_fix.push(text.to_owned());
                            }
                            "NOTES" if !text.is_empty() => {
                                if !judgment.notes.is_empty() {
                                    judgment.notes.push('\n');
                                }
                                judgment.notes.push_str(text);
                            }
                            _ => {}
                        }
                    }
                    "SUMMARY" => {
                        if let Some(open) = ship.as_mut() {
                            open.summary = text.to_owned();
                        }
                    }
                    "PANELIST" if !ignoring => {
                        if let (Some(judgment), Some(open)) = (panelist.take(), round.as_mut()) {
                            open.judgments.push(judgment);
                        }
                    }
                    "ROUND_END" if !ignoring => {
                        if let Some(open) = round.take() {
                            let mut closed_round =
                                panel.close_round_with(open.n, open.judgments, open.warnings);
                            if let Some(claimed) = open.claimed {
                                closed_round
                                    .warnings
                                    .extend(panel.check_claim(&closed_round, claimed));
                            }
                            if let Some(artifact) = open.artifact {
                                artifacts.insert(open.n, artifact);
                            }
                            closed.push(closed_round);
                        }
                    }
                    "ROUND" => {
                        // A round with no ROUND_END never closed and does not count.
                        round = None;
                        panelist = None;
                        ignoring = false;
                    }
                    "SHIP" => {
                        let Some(open) = ship.take() else { continue };
                        match closed.iter_mut().find(|r| r.n == open.round) {
                            None => warnings.push(PanelWarning::RoundNotOpen { round: open.round }),
                            Some(target) => {
                                if let Some(claimed) = open.composite {
                                    target.warnings.extend(panel.check_claim(target, claimed));
                                }
                                accepted = Some(ShipClaim {
                                    round: open.round,
                                    composite: open.composite,
                                    artifact: open.artifact.unwrap_or_default(),
                                    summary: open.summary,
                                });
                            }
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }

    Transcript {
        report: panel.conclude(closed, None),
        artifacts,
        ship: accepted,
        warnings,
        parser_warnings,
    }
}

fn u32_attr(attrs: &Map<String, Value>, name: &str) -> Option<u32> {
    attrs
        .get(name)
        .and_then(Value::as_u64)
        .and_then(|n| u32::try_from(n).ok())
}
