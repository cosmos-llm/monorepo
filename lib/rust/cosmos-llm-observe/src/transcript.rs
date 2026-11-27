//! A readable JSONL transcript of a run (feature `agent`).
//!
//! The transcript is the human-oriented sibling of the session log: one
//! header line, then what was said and done. Adjacent text deltas become one
//! `text` block and adjacent reasoning deltas one `thinking` block; tool calls
//! and results are kept whole; telemetry (turn boundaries, usage, approvals,
//! streaming argument and output fragments, timelines) is dropped.
//!
//! Every line passes through an [`EventRedactor`] before it is written. Text
//! blocks are redacted after merging, so a secret split across deltas is
//! still caught. Tool inputs and results follow the payload policy, which
//! drops unlisted tools by default.

use cosmos_llm_tool::{AgentEvent, ToolOutcome};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::events::EventRedactor;

/// The schema name in a transcript header.
pub const TRANSCRIPT_SCHEMA: &str = "cosmos-llm-transcript";

/// The transcript format version.
pub const TRANSCRIPT_V: u32 = 1;

/// One transcript line.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TranscriptLine {
    /// The first line.
    Header {
        /// [`TRANSCRIPT_SCHEMA`].
        schema: String,
        /// [`TRANSCRIPT_V`].
        v: u32,
        /// The run, if known.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        run_id: Option<String>,
    },
    /// Something the user said.
    User {
        /// What they said.
        text: String,
    },
    /// A block of the model's text.
    Text {
        /// The text.
        text: String,
    },
    /// A block of the model's reasoning.
    Thinking {
        /// The reasoning.
        text: String,
    },
    /// A tool call, as the model made it.
    ToolCall {
        /// The model's id for the call.
        call_id: String,
        /// The tool's name (or its family, if the policy hides it).
        name: String,
        /// The arguments.
        input: Value,
    },
    /// A tool's result.
    ToolResult {
        /// The call.
        call_id: String,
        /// What it produced.
        result: ToolOutcome,
    },
    /// The run failed.
    Error {
        /// What went wrong.
        message: String,
    },
}

/// Builds a transcript from a run's events. See the [module docs](self).
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::events::EventRedactor;
/// use cosmos_llm_observe::transcript::Transcript;
/// use cosmos_llm_observe::{PayloadPolicy, Redactor};
/// use cosmos_llm_tool::AgentEvent;
///
/// let mut t = Transcript::new(EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin()));
/// t.user("Say hi");
/// t.push(&AgentEvent::TurnStarted { turn: 1 });
/// t.push(&AgentEvent::TextDelta { text: "Hi ".into() });
/// t.push(&AgentEvent::TextDelta { text: "there".into() });
///
/// let jsonl = t.to_jsonl();
/// let lines: Vec<&str> = jsonl.lines().collect();
/// assert_eq!(lines.len(), 3);
/// assert_eq!(lines[2], r#"{"type":"text","text":"Hi there"}"#);
/// ```
#[derive(Debug)]
pub struct Transcript {
    redactor: EventRedactor,
    run_id: Option<String>,
    lines: Vec<TranscriptLine>,
    /// Raw text being merged: `(is_thinking, text)`.
    pending: Option<(bool, String)>,
}

impl Transcript {
    /// An empty transcript.
    pub fn new(redactor: EventRedactor) -> Self {
        Self {
            redactor,
            run_id: None,
            lines: Vec::new(),
            pending: None,
        }
    }

    /// Names the run in the header.
    #[must_use]
    pub fn for_run(mut self, run_id: impl Into<String>) -> Self {
        self.run_id = Some(run_id.into());
        self
    }

    /// Adds a user message, such as the prompt that started the run.
    pub fn user(&mut self, text: &str) {
        self.flush();
        let text = self.redact_text(text);
        self.lines.push(TranscriptLine::User { text });
    }

    /// Adds one event.
    pub fn push(&mut self, event: &AgentEvent) {
        let delta = match event {
            AgentEvent::TextDelta { text } => Some((false, text)),
            AgentEvent::ThinkingDelta { text } => Some((true, text)),
            _ => None,
        };
        if let Some((thinking, text)) = delta {
            match &mut self.pending {
                Some((t, buf)) if *t == thinking => buf.push_str(text),
                _ => {
                    self.flush();
                    self.pending = Some((thinking, text.clone()));
                }
            }
            return;
        }
        // Streaming fragments of a call are not boundaries between blocks.
        if matches!(
            event,
            AgentEvent::ToolCallStarted { .. }
                | AgentEvent::ToolCallArgsDelta { .. }
                | AgentEvent::ToolOutputDelta { .. }
        ) {
            // Still seen by the redactor, which learns call ids from them.
            self.redactor.redact_event(event);
            return;
        }
        self.flush();
        let line = match self.redactor.redact_event(event) {
            AgentEvent::InputDelivered { text } => TranscriptLine::User { text },
            AgentEvent::ToolCallReady {
                call_id,
                name,
                input,
                ..
            } => TranscriptLine::ToolCall {
                call_id,
                name,
                input,
            },
            AgentEvent::ToolFinished { call_id, result } => {
                TranscriptLine::ToolResult { call_id, result }
            }
            AgentEvent::Error { message, .. } => TranscriptLine::Error { message },
            _ => return,
        };
        self.lines.push(line);
    }

    fn redact_text(&mut self, text: &str) -> String {
        match self.redactor.redact_event(&AgentEvent::TextDelta {
            text: text.to_owned(),
        }) {
            AgentEvent::TextDelta { text } => text,
            _ => String::new(),
        }
    }

    fn flush(&mut self) {
        let Some((thinking, text)) = self.pending.take() else {
            return;
        };
        // Empty reasoning frames carry nothing worth a line.
        if text.is_empty() {
            return;
        }
        let text = self.redact_text(&text);
        self.lines.push(if thinking {
            TranscriptLine::Thinking { text }
        } else {
            TranscriptLine::Text { text }
        });
    }

    /// The lines so far, header first.
    pub fn lines(&mut self) -> Vec<TranscriptLine> {
        self.flush();
        let mut out = vec![TranscriptLine::Header {
            schema: TRANSCRIPT_SCHEMA.to_owned(),
            v: TRANSCRIPT_V,
            run_id: self.run_id.clone(),
        }];
        out.extend(self.lines.iter().cloned());
        out
    }

    /// The transcript as JSON lines, each ending in a newline.
    pub fn to_jsonl(&mut self) -> String {
        self.lines()
            .iter()
            .filter_map(|l| serde_json::to_string(l).ok())
            .map(|l| l + "\n")
            .collect()
    }
}

/// The transcript of `events`, after an optional `prompt`, as JSONL.
pub fn export_jsonl(
    prompt: Option<&str>,
    events: &[AgentEvent],
    redactor: EventRedactor,
) -> String {
    let mut t = Transcript::new(redactor);
    if let Some(p) = prompt {
        t.user(p);
    }
    for e in events {
        t.push(e);
    }
    t.to_jsonl()
}
