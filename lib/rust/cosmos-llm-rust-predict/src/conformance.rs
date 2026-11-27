//! Protocol conformance runs: call a model over a devset and measure
//! whether its replies follow a tagged output protocol.
//!
//! A [`Protocol`] is a [`TaggedGrammar`] plus two functions: one renders an
//! example's inputs as messages, and one reads the parsed events and says
//! whether they hold a complete result. [`Protocol::observe`] drains a whole
//! reply through a lenient parser, so every soft warning is recorded rather
//! than raised, even one after the result, and returns an
//! [`Observation`]. [`Conformance`] does that for every example and
//! classifies the rows with `cosmos_llm_evaluate::conformance::classify`.
//!
//! The report feeds `cosmos_llm_evaluate::ratchet` through
//! `DailyStat::from_report`, and, with the `client` feature,
//! [`record_health`] marks the model in a `cosmos_llm::ModelHealth` when a
//! run was not protocol-clean.

use std::sync::Arc;

use futures_util::stream::{self, StreamExt};
use serde_json::{Map, Value};

use cosmos_llm_adapter::tagged::{TaggedEvent, TaggedGrammar, TaggedStreamParser};
use cosmos_llm_adapter::Message;
use cosmos_llm_evaluate::conformance::{
    ConformanceReport, ConformanceRow, Observation, ResultState,
};
use cosmos_llm_evaluate::panel::Panel;
use cosmos_llm_example::Example;

use crate::critique::{critique_grammar, lower_transcript};
use crate::model::{CallOptions, LanguageModel};

/// How many examples [`Conformance`] runs at once by default.
pub const DEFAULT_CONFORMANCE_CONCURRENCY: usize = 4;

type Render = dyn Fn(&Map<String, Value>) -> Vec<Message> + Send + Sync;
type Read = dyn Fn(&[TaggedEvent]) -> Observation + Send + Sync;

/// A tagged output protocol: its grammar, how to prompt for it, and how to
/// tell a complete result.
#[derive(Clone)]
pub struct Protocol {
    name: String,
    grammar: TaggedGrammar,
    render: Arc<Render>,
    read: Arc<Read>,
}

impl std::fmt::Debug for Protocol {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Protocol")
            .field("name", &self.name)
            .finish_non_exhaustive()
    }
}

impl Protocol {
    /// A protocol named `name`.
    ///
    /// `render` turns an example's inputs into the messages to send. `read`
    /// gets every event of a reply that parsed and returns the protocol's
    /// own reading: its `result`, plus any warnings of its own (a composite
    /// that does not add up, say). Parser warnings are added by
    /// [`Protocol::observe`]; `read` does not need to repeat them.
    pub fn new<R, F>(name: impl Into<String>, grammar: TaggedGrammar, render: R, read: F) -> Self
    where
        R: Fn(&Map<String, Value>) -> Vec<Message> + Send + Sync + 'static,
        F: Fn(&[TaggedEvent]) -> Observation + Send + Sync + 'static,
    {
        Self {
            name: name.into(),
            grammar,
            render: Arc::new(render),
            read: Arc::new(read),
        }
    }

    /// The one-call critique protocol for `panel` ([`critique_grammar`]).
    ///
    /// The result is the `SHIP` block the host accepted. It is complete
    /// when every role on the panel reported in the round it ships;
    /// otherwise the missing roles are named. Every panel warning the host
    /// raised while re-scoring (a composite mismatch, a weak debate, a ship
    /// for a round that never closed) counts as a warning.
    pub fn critique<R>(panel: Panel, render: R) -> Self
    where
        R: Fn(&Map<String, Value>) -> Vec<Message> + Send + Sync + 'static,
    {
        let grammar = critique_grammar(&panel);
        Self::new("critique", grammar, render, move |events| {
            let transcript = lower_transcript(&panel, events);
            let mut seen = Observation::default();
            let round_warnings = transcript.report.rounds.iter().flat_map(|r| &r.warnings);
            for w in transcript.warnings.iter().chain(round_warnings) {
                seen = seen.with_warning(serde_json::to_string(w).unwrap_or_default());
            }
            seen.result = match &transcript.ship {
                None => ResultState::Absent,
                Some(ship) => {
                    let round = transcript.report.rounds.iter().find(|r| r.n == ship.round);
                    let missing: Vec<String> = panel
                        .judges
                        .iter()
                        .map(|j| j.role.clone())
                        .filter(|role| {
                            !round.is_some_and(|r| r.judgments.iter().any(|j| &j.role == role))
                        })
                        .collect();
                    if missing.is_empty() {
                        ResultState::Complete
                    } else {
                        ResultState::Incomplete { missing }
                    }
                }
            };
            seen
        })
    }

    /// The name, used as the report's module.
    pub fn name(&self) -> &str {
        &self.name
    }

    /// The grammar.
    pub fn grammar(&self) -> &TaggedGrammar {
        &self.grammar
    }

    /// The messages for `inputs`.
    pub fn render(&self, inputs: &Map<String, Value>) -> Vec<Message> {
        (self.render)(inputs)
    }

    /// Drains `reply` through a lenient parser and records what it saw.
    ///
    /// The parser's soft warnings come first, in stream order, then the
    /// protocol's own. A reply that breaks the grammar's structure is a
    /// `parse_error`, with the warnings seen before it kept.
    pub fn observe(&self, reply: &str) -> Observation {
        let mut parser = match TaggedStreamParser::new(self.grammar.clone()) {
            Ok(parser) => parser,
            Err(e) => return Observation::errored(e.to_string()),
        };
        let mut events = Vec::new();
        let parsed = parser
            .feed_str(reply)
            .and_then(|mut got| {
                events.append(&mut got);
                parser.finish()
            })
            .map(|mut got| events.append(&mut got));
        let warnings: Vec<String> = events
            .iter()
            .filter_map(|e| match e {
                TaggedEvent::Warning(w) => Some(w.to_string()),
                _ => None,
            })
            .collect();
        let mut seen = match parsed {
            Err(e) => Observation::parse_failed(e.to_string()),
            Ok(()) => (self.read)(&events),
        };
        let own = std::mem::take(&mut seen.warnings);
        seen.warnings = warnings.into_iter().chain(own).collect();
        seen
    }
}

/// Runs a [`Protocol`] against one model over a devset.
///
/// ```
/// use std::sync::Arc;
/// use cosmos_llm_adapter::Message;
/// use cosmos_llm_adapter::tagged::{TagSpec, TaggedEvent, TaggedGrammar};
/// use cosmos_llm_evaluate::conformance::Observation;
/// use cosmos_llm_example::Example;
/// use cosmos_llm_predict::conformance::{Conformance, Protocol};
/// use cosmos_llm_predict::{CallOptions, Completion, LanguageModel, PredictError};
/// use futures_util::future::BoxFuture;
/// use serde_json::json;
///
/// struct Echo;
/// impl LanguageModel for Echo {
///     fn complete<'a>(&'a self, m: &'a [Message], _: &'a CallOptions)
///         -> BoxFuture<'a, Result<Completion, PredictError>> {
///         let text = m[0].content.clone();
///         Box::pin(async move { Ok(Completion { text, ..Completion::default() }) })
///     }
///     fn identity(&self) -> String { "echo".into() }
/// }
///
/// let grammar = TaggedGrammar::new(["answer"]).with_tag(TagSpec::text("answer"));
/// let protocol = Protocol::new(
///     "answer",
///     grammar,
///     |inputs| vec![Message::user(inputs["reply"].as_str().unwrap())],
///     |events| {
///         let done = events.iter().any(|e| matches!(e, TaggedEvent::Close { tag, .. } if tag == "answer"));
///         if done { Observation::complete() } else { Observation::default() }
///     },
/// );
/// let devset: Vec<Example> = ["<answer>4</answer>", "four", "<answer>4</wrong>"]
///     .iter()
///     .map(|r| Example::from_value(json!({ "reply": r })).unwrap().with_inputs(["reply"]))
///     .collect();
///
/// # tokio_test::block_on(async {
/// let report = Conformance::new(protocol, Arc::new(Echo)).run(&devset).await;
/// assert_eq!(report.summary(), "echo on answer: 33.3% shipped, 66.7% clean (1/3 shipped, 1 degraded, 1 failed)");
/// # })
/// ```
pub struct Conformance {
    protocol: Protocol,
    model: Arc<dyn LanguageModel>,
    model_id: Option<String>,
    options: CallOptions,
    concurrency: usize,
}

impl Conformance {
    /// A run of `protocol` against `model`.
    pub fn new(protocol: Protocol, model: Arc<dyn LanguageModel>) -> Self {
        Self {
            protocol,
            model,
            model_id: None,
            options: CallOptions::default(),
            concurrency: DEFAULT_CONFORMANCE_CONCURRENCY,
        }
    }

    /// Per-call options, such as the model name.
    #[must_use]
    pub fn options(mut self, options: CallOptions) -> Self {
        self.options = options;
        self
    }

    /// Names the model in the report. Defaults to `options.model`, else
    /// the backend's identity.
    #[must_use]
    pub fn model_id(mut self, id: impl Into<String>) -> Self {
        self.model_id = Some(id.into());
        self
    }

    /// How many examples run at once; at least 1.
    #[must_use]
    pub fn concurrency(mut self, n: usize) -> Self {
        self.concurrency = n.max(1);
        self
    }

    /// The model's name in the report.
    pub fn model_name(&self) -> String {
        self.model_id
            .clone()
            .or_else(|| self.options.model.clone())
            .unwrap_or_else(|| self.model.identity())
    }

    /// Runs one example: a failed call is an `error`, anything else is
    /// what [`Protocol::observe`] saw in the reply.
    pub async fn observe(&self, inputs: &Map<String, Value>) -> Observation {
        let messages = self.protocol.render(inputs);
        match self.model.complete(&messages, &self.options).await {
            Ok(completion) => self.protocol.observe(&completion.text),
            Err(e) => Observation::errored(e.to_string()),
        }
    }

    /// Runs every example and classifies each row. Never fails: a failing
    /// call is a `failed` row, so one bad example cannot lose the report.
    pub async fn run(&self, devset: &[Example]) -> ConformanceReport {
        let rows: Vec<ConformanceRow> = stream::iter(devset.iter().enumerate())
            .map(|(index, example)| async move {
                let seen = self.observe(&example.inputs()).await;
                ConformanceRow::from_observation(index, &seen)
            })
            .buffer_unordered(self.concurrency)
            .collect()
            .await;
        ConformanceReport::new(self.model_name(), self.protocol.name(), rows)
    }
}

/// Marks `report.model` in `health` when a run had a protocol problem (a
/// degraded run, or one that ended with no result), with the first such
/// row's reason and detail and [`HealthSource::Conformance`]. A report whose
/// only failures are failed calls marks nothing: those are the provider's,
/// for `ModelHealth::mark_failure`. Returns the mark written, if any.
///
/// [`HealthSource::Conformance`]: cosmos_llm::HealthSource::Conformance
#[cfg(feature = "client")]
pub fn record_health(
    health: &cosmos_llm::ModelHealth,
    report: &ConformanceReport,
    ttl: std::time::Duration,
) -> Option<cosmos_llm::HealthMark> {
    use cosmos_llm_evaluate::conformance::Outcome;
    let row = report.first_protocol_problem()?;
    let detail = match &row.outcome {
        Outcome::Degraded { detail, .. } | Outcome::Failed { detail, .. } => detail.as_str(),
        _ => "",
    };
    Some(health.mark(
        &report.model,
        cosmos_llm::HealthSource::Conformance,
        row.outcome.reason(),
        detail,
        ttl,
    ))
}
