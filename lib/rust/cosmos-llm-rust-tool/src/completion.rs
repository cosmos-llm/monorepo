//! Did a run that ended "successfully" actually finish, and did it deliver
//! what it was asked for?
//!
//! [`StopReason`] says why the loop stopped. Two more questions remain once
//! it says [`Finished`](StopReason::Finished):
//!
//! - **[`Completion`]**: did the model finish, or did it run out of output
//!   tokens, hand control back with a question, or leave work open?
//!   [`Completion::assess`] is a pure function of [`CompletionEvidence`].
//! - **[`DeliverableCheck`]**: when the run declared an [`OutputContract`]
//!   (a file it must produce), does that file exist, was it written during
//!   this run, can it be read, and is it the declared type?
//!   [`OutputContract::check`] answers from the filesystem and the run's
//!   [`RunWrites`].
//!
//! Both land on `RunOutcome` and are sent as [`AgentEvent::RunVerdict`].
//! [`classify_run`](crate::classify_run) treats a failed contract as a
//! `client_product` failure.
//!
//! # Completion, in order
//!
//! The first rule that applies wins:
//!
//! 1. `truncated`: the final response stopped for length (`length`,
//!    `max_tokens`, `max_output_tokens`), however complete the text looks.
//! 2. `no_signal`: the run did not finish (step cap, budget, interrupt, ...).
//! 3. `unfinished`: the caller reported open todo items.
//! 4. `done_authenticated`: the final turn carries an authenticated done
//!    marker ([`cosmos_llm::MarkerProtocol`]) that is outside a code fence and
//!    followed by visible text.
//! 5. `asked_user`: the final turn's last line of prose is a question. That
//!    is handing control back, not unfinished work.
//! 6. `no_signal`: a done marker was expected and is missing.
//! 7. `done`.
//!
//! ```
//! use cosmos_llm_tool::completion::{Completion, CompletionEvidence};
//! use cosmos_llm_tool::StopReason;
//!
//! let mut e = CompletionEvidence::new(StopReason::Finished);
//! e.final_text = "All tests pass.".into();
//! e.finish_reason = Some("max_tokens".into());
//! assert!(matches!(Completion::assess(&e), Completion::Truncated { .. }));
//!
//! e.finish_reason = Some("stop".into());
//! e.final_text = "Should I also update the docs?".into();
//! assert_eq!(Completion::assess(&e), Completion::AskedUser);
//! ```

use cosmos_llm::Marker;
use serde::{Deserialize, Serialize};

use crate::agent::StopReason;
pub use crate::contract::{
    target_path, DeliverableCheck, DeliverableStatus, OutputContract, RunWrites,
};
use crate::events::AgentEvent;

/// Finish reasons that mean the model ran out of output tokens.
const LENGTH_REASONS: [&str; 4] = ["length", "max_tokens", "max_output_tokens", "model_length"];

/// Whether a provider finish reason means the output was cut for length.
pub fn is_length_finish(reason: &str) -> bool {
    let reason = reason.to_ascii_lowercase();
    LENGTH_REASONS.contains(&reason.as_str())
}

/// Whether the run finished what it was doing. See the [module docs](self)
/// for the rules.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Completion {
    /// The model ended its turn with nothing left open.
    Done,
    /// As `done`, and the model wrote the authenticated done marker.
    DoneAuthenticated,
    /// The final response was cut off for length.
    Truncated {
        /// The provider's finish reason.
        finish_reason: String,
    },
    /// The model ended by asking the user something.
    AskedUser,
    /// Todo items are still open.
    Unfinished {
        /// The open items.
        todos: Vec<String>,
    },
    /// Nothing says the work is finished: the run stopped for another
    /// reason, or an expected done marker is missing.
    NoSignal {
        /// Why the run stopped.
        stop: StopReason,
    },
}

impl Completion {
    /// Assesses a run. Pure: same evidence, same verdict.
    pub fn assess(e: &CompletionEvidence) -> Self {
        if let Some(reason) = e.finish_reason.as_deref().filter(|r| is_length_finish(r)) {
            return Self::Truncated {
                finish_reason: reason.to_owned(),
            };
        }
        if e.stop != StopReason::Finished {
            return Self::NoSignal { stop: e.stop };
        }
        if !e.open_todos.is_empty() {
            return Self::Unfinished {
                todos: e.open_todos.clone(),
            };
        }
        if let Some(name) = &e.done_marker {
            let signalled = e.markers.iter().any(|m| {
                m.name == *name
                    && m.authenticated
                    && !m.fenced
                    && e.final_text
                        .get(m.offset..)
                        .is_some_and(|rest| !rest.trim().is_empty())
            });
            if signalled {
                return Self::DoneAuthenticated;
            }
        }
        if ends_with_question(&e.final_text) {
            return Self::AskedUser;
        }
        if e.done_marker.is_some() {
            return Self::NoSignal { stop: e.stop };
        }
        Self::Done
    }

    /// Whether the run can be read as finished: `done`,
    /// `done_authenticated` or `asked_user`.
    pub fn is_complete(&self) -> bool {
        matches!(self, Self::Done | Self::DoneAuthenticated | Self::AskedUser)
    }
}

/// Whether the last line of prose in `text` (outside code fences) is a
/// question.
fn ends_with_question(text: &str) -> bool {
    let mut fenced = false;
    let mut last = None;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            fenced = !fenced;
            last = None;
            continue;
        }
        if !fenced && !trimmed.is_empty() {
            last = Some(trimmed);
        }
    }
    !fenced && last.is_some_and(|l| l.ends_with('?') || l.ends_with('？'))
}

/// What [`Completion::assess`] reads.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct CompletionEvidence {
    /// Why the loop stopped.
    pub stop: StopReason,
    /// The final response's finish reason.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finish_reason: Option<String>,
    /// The final turn's visible text, markers removed.
    #[serde(default)]
    pub final_text: String,
    /// Markers found in the final turn.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub markers: Vec<Marker>,
    /// Todo items still open, from whatever tracks them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub open_todos: Vec<String>,
    /// The tag name of the done marker the model was told to write.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub done_marker: Option<String>,
}

impl CompletionEvidence {
    /// Evidence with only the stop reason.
    pub fn new(stop: StopReason) -> Self {
        Self {
            stop,
            finish_reason: None,
            final_text: String::new(),
            markers: Vec::new(),
            open_todos: Vec::new(),
            done_marker: None,
        }
    }

    /// The final turn's text and markers, read from a run's events: what
    /// follows the last `TurnStarted`.
    pub fn from_events(
        events: &[AgentEvent],
        stop: StopReason,
        finish_reason: Option<String>,
    ) -> Self {
        let start = events
            .iter()
            .rposition(|e| matches!(e, AgentEvent::TurnStarted { .. }))
            .unwrap_or(0);
        let mut e = Self::new(stop);
        e.finish_reason = finish_reason;
        for event in &events[start..] {
            match event {
                AgentEvent::TextDelta { text } => e.final_text.push_str(text),
                AgentEvent::Marker { marker } => e.markers.push(marker.clone()),
                _ => {}
            }
        }
        e
    }
}

/// What [`AgentEvent::RunVerdict`] carries, and `RunOutcome` holds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RunVerdict {
    /// Whether the work finished.
    pub completion: Completion,
    /// The output contract's result, when the run declared one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deliverable: Option<DeliverableCheck>,
}

impl RunVerdict {
    /// A verdict.
    pub fn new(completion: Completion, deliverable: Option<DeliverableCheck>) -> Self {
        Self {
            completion,
            deliverable,
        }
    }

    /// Complete, and any contract met.
    pub fn is_success(&self) -> bool {
        self.completion.is_complete() && self.deliverable.as_ref().map_or(true, |d| d.is_valid())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn evidence(text: &str) -> CompletionEvidence {
        let mut e = CompletionEvidence::new(StopReason::Finished);
        e.final_text = text.into();
        e.finish_reason = Some("stop".into());
        e
    }

    fn done_marker(offset: usize, authenticated: bool, fenced: bool) -> Marker {
        let mut p = cosmos_llm::MarkerProtocol::done()
            .with_nonce("k")
            .extractor();
        let key = if authenticated { "k" } else { "x" };
        let text = format!(
            "{}{}<cosmos-done key=\"{key}\"/>",
            if fenced { "```\n" } else { "" },
            "a".repeat(offset - if fenced { 4 } else { 0 })
        );
        let mut m = p.feed(&text).markers.remove(0);
        m.offset = offset;
        m
    }

    #[test]
    fn max_tokens_is_truncated_even_when_the_text_looks_complete() {
        for reason in ["max_tokens", "length", "MAX_OUTPUT_TOKENS"] {
            let mut e = evidence("Everything is done. All tests pass.");
            e.finish_reason = Some(reason.into());
            assert_eq!(
                Completion::assess(&e),
                Completion::Truncated {
                    finish_reason: reason.into()
                }
            );
        }
    }

    #[test]
    fn a_run_that_did_not_finish_has_no_signal() {
        let mut e = evidence("working on it");
        e.stop = StopReason::Steps;
        assert_eq!(
            Completion::assess(&e),
            Completion::NoSignal {
                stop: StopReason::Steps
            }
        );
    }

    #[test]
    fn open_todos_are_unfinished() {
        let mut e = evidence("done");
        e.open_todos = vec!["write tests".into()];
        assert!(matches!(
            Completion::assess(&e),
            Completion::Unfinished { .. }
        ));
    }

    #[test]
    fn a_closing_question_hands_control_back() {
        assert_eq!(
            Completion::assess(&evidence("I fixed it.\n\nWant me to push?\n")),
            Completion::AskedUser
        );
        assert_eq!(
            Completion::assess(&evidence("Usage:\n```\nwhat?\n```")),
            Completion::Done
        );
        assert_eq!(
            Completion::assess(&evidence("Is it? Yes. It works.")),
            Completion::Done
        );
    }

    #[test]
    fn an_authenticated_marker_followed_by_text_is_done_authenticated() {
        let mut e = evidence("aaaa Summary: fixed.");
        e.done_marker = Some("cosmos-done".into());
        e.markers = vec![done_marker(4, true, false)];
        assert_eq!(Completion::assess(&e), Completion::DoneAuthenticated);

        // Nothing after it.
        e.final_text = "aaaa".into();
        assert!(matches!(
            Completion::assess(&e),
            Completion::NoSignal { .. }
        ));
    }

    #[test]
    fn a_marker_inside_a_code_fence_is_ignored() {
        let mut e = evidence("```\naaaa\n```\nThe marker looks like that.");
        e.done_marker = Some("cosmos-done".into());
        e.markers = vec![done_marker(8, true, true)];
        assert!(e.markers[0].fenced);
        assert!(matches!(
            Completion::assess(&e),
            Completion::NoSignal { .. }
        ));
    }

    #[test]
    fn a_wrong_key_does_not_count() {
        let mut e = evidence("aaaa done");
        e.done_marker = Some("cosmos-done".into());
        e.markers = vec![done_marker(4, false, false)];
        assert!(matches!(
            Completion::assess(&e),
            Completion::NoSignal { .. }
        ));
    }

    #[test]
    fn evidence_reads_the_final_turn() {
        let marker = done_marker(2, true, false);
        let events = vec![
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::TextDelta { text: "old".into() },
            AgentEvent::TurnStarted { turn: 2 },
            AgentEvent::TextDelta { text: "ok".into() },
            AgentEvent::Marker {
                marker: marker.clone(),
            },
            AgentEvent::TextDelta {
                text: " bye".into(),
            },
        ];
        let e = CompletionEvidence::from_events(&events, StopReason::Finished, None);
        assert_eq!(e.final_text, "ok bye");
        assert_eq!(e.markers, vec![marker]);
    }
}
