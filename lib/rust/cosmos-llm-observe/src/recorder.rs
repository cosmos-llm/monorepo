//! Building an [`EvalRecord`] from a run's events (feature `agent`).
//!
//! [`EvalRecorder`] subscribes to a run the way
//! [`TraceBuilder`](crate::trace::TraceBuilder) does: push each
//! [`AgentEvent`] as it happens, then [`finish`](EvalRecorder::finish). It
//! takes from the stream:
//!
//! - the final answer: the text of the last turn that wrote any, merged from
//!   its deltas and masked whole (so a secret split across deltas is still
//!   caught), as output field `answer` (see [`output_field`](EvalRecorder::output_field));
//! - usage, from the last `Usage` event's running total;
//! - the outcome, from `RunVerdict` (or `failed` after an `Error` with no
//!   verdict).
//!
//! Inputs, the prompt digest and the model come from the host, through
//! [`builder`](EvalRecorder::builder): the loop's events do not carry them.
//! Tool payloads are never recorded.

use cosmos_llm_tool::{AgentEvent, Completion, RunVerdict};
use serde_json::Value;

use crate::record::{EvalRecord, RecordBuilder, RecordOutcome, RecordUsage};
use crate::redactor::Redactor;

/// The output field the final answer goes in unless set otherwise.
pub const DEFAULT_OUTPUT_FIELD: &str = "answer";

/// Maps a verdict to a record outcome.
pub fn outcome_of(verdict: &RunVerdict) -> RecordOutcome {
    if verdict.is_success() {
        return RecordOutcome::Success;
    }
    match &verdict.completion {
        Completion::Truncated { .. } => RecordOutcome::Truncated,
        Completion::AskedUser => RecordOutcome::AskedUser,
        Completion::Unfinished { .. } => RecordOutcome::Unfinished,
        Completion::NoSignal { .. } => RecordOutcome::NoSignal,
        // Complete, so the deliverable is what failed.
        _ if verdict.completion.is_complete() => RecordOutcome::DeliverableInvalid,
        _ => RecordOutcome::Unknown,
    }
}

/// Builds one run's eval record from its events. See the [module docs](self).
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::recorder::EvalRecorder;
/// use cosmos_llm_observe::record::RecordOutcome;
/// use cosmos_llm_observe::Redactor;
/// use cosmos_llm_tool::{AgentEvent, Completion, RunVerdict};
/// use serde_json::json;
///
/// let mut rec = EvalRecorder::new("run-1", Redactor::builtin());
/// rec.builder(|b| b.input("question", json!("hi")).model("m").prompt_digest("abc"));
/// rec.push(&AgentEvent::TurnStarted { turn: 1 });
/// rec.push(&AgentEvent::TextDelta { text: "key sk-ant-api03-".into() });
/// rec.push(&AgentEvent::TextDelta { text: "abcdefghijklmnopqrstuvwxyz0123456789".into() });
/// rec.push(&AgentEvent::RunVerdict { verdict: RunVerdict::new(Completion::Done, None) });
///
/// let record = rec.finish();
/// assert!(record.is_complete());
/// assert_eq!(record.outcome(), RecordOutcome::Success);
/// assert_eq!(record.outputs()["answer"], "key [REDACTED:anthropic]");
/// ```
#[derive(Debug)]
pub struct EvalRecorder {
    builder: Option<RecordBuilder>,
    output_field: String,
    turn_text: String,
    last_text: Option<String>,
    usage: Option<RecordUsage>,
    outcome: Option<RecordOutcome>,
    traced: bool,
}

impl EvalRecorder {
    /// A recorder for run `run_id`; everything recorded is masked with
    /// `redactor`.
    pub fn new(run_id: impl Into<String>, redactor: Redactor) -> Self {
        Self {
            builder: Some(EvalRecord::builder(run_id, redactor)),
            output_field: DEFAULT_OUTPUT_FIELD.to_owned(),
            turn_text: String::new(),
            last_text: None,
            usage: None,
            outcome: None,
            traced: false,
        }
    }

    /// Names the output field the final answer goes in.
    #[must_use]
    pub fn output_field(mut self, field: impl Into<String>) -> Self {
        self.output_field = field.into();
        self
    }

    /// Adds what the host knows: inputs, the prompt digest, the model,
    /// feedback.
    pub fn builder(&mut self, f: impl FnOnce(RecordBuilder) -> RecordBuilder) {
        if let Some(b) = self.builder.take() {
            self.builder = Some(f(b));
        }
    }

    fn end_turn(&mut self) {
        if !self.turn_text.is_empty() {
            self.last_text = Some(std::mem::take(&mut self.turn_text));
        }
    }

    /// Adds one event.
    pub fn push(&mut self, event: &AgentEvent) {
        self.traced = true;
        match event {
            AgentEvent::TurnStarted { .. } => {
                self.end_turn();
            }
            AgentEvent::TextDelta { text } => self.turn_text.push_str(text),
            AgentEvent::TurnFinished { .. } => self.end_turn(),
            AgentEvent::Usage { total, .. } => {
                self.usage = Some(
                    RecordUsage::new(total.prompt_tokens, total.completion_tokens)
                        .with_cost(total.cost),
                );
                if let Some(u) = &mut self.usage {
                    u.total_tokens = total.total_tokens;
                }
            }
            AgentEvent::RunVerdict { verdict } => self.outcome = Some(outcome_of(verdict)),
            AgentEvent::Error { .. } if self.outcome.is_none() => {
                self.outcome = Some(RecordOutcome::Failed);
            }
            _ => {}
        }
    }

    /// The record.
    pub fn finish(mut self) -> EvalRecord {
        self.end_turn();
        let mut b = self
            .builder
            .take()
            .expect("the builder is only taken while being replaced");
        if let Some(text) = self.last_text.take() {
            b = b.output(self.output_field.clone(), Value::String(text));
        }
        if let Some(usage) = self.usage.take() {
            b = b.usage(usage);
        }
        if let Some(outcome) = self.outcome {
            b = b.outcome(outcome);
        }
        if self.traced {
            b = b.traced();
        }
        b.build()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::record::Reason;
    use cosmos_llm_tool::{DeliverableCheck, TurnStop};

    #[test]
    fn the_last_turn_with_text_is_the_answer() {
        let mut rec = EvalRecorder::new("r", Redactor::builtin()).output_field("reply");
        for e in [
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::TextDelta {
                text: "Let me look.".into(),
            },
            AgentEvent::TurnFinished {
                turn: 1,
                stop: TurnStop::ToolUse,
            },
            AgentEvent::TurnStarted { turn: 2 },
            AgentEvent::TextDelta {
                text: "It is 4.".into(),
            },
            AgentEvent::TurnFinished {
                turn: 2,
                stop: TurnStop::Finished,
            },
            AgentEvent::TurnStarted { turn: 3 },
        ] {
            rec.push(&e);
        }
        let r = rec.finish();
        assert_eq!(r.outputs()["reply"], "It is 4.");
        assert!(r.completeness().contains(&Reason::OutcomeMissing));
        assert!(!r.completeness().contains(&Reason::TraceNotMaterialized));
    }

    #[test]
    fn errors_and_verdicts_set_the_outcome() {
        let mut rec = EvalRecorder::new("r", Redactor::builtin());
        rec.push(&AgentEvent::Error {
            message: "boom".into(),
            retryable: false,
        });
        assert_eq!(rec.finish().outcome(), RecordOutcome::Failed);

        let v = RunVerdict::new(
            Completion::Unfinished {
                todos: vec!["x".into()],
            },
            None,
        );
        assert_eq!(outcome_of(&v), RecordOutcome::Unfinished);
        let missing: DeliverableCheck =
            serde_json::from_value(serde_json::json!({"status": "entry_missing", "path": "o.md"}))
                .unwrap();
        let v = RunVerdict::new(Completion::Done, Some(missing));
        assert_eq!(outcome_of(&v), RecordOutcome::DeliverableInvalid);
    }

    #[test]
    fn a_record_with_no_events_is_not_materialized() {
        let r = EvalRecorder::new("r", Redactor::builtin()).finish();
        assert!(r.completeness().contains(&Reason::TraceNotMaterialized));
    }
}
