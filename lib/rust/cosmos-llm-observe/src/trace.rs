//! Turning a run's [`AgentEvent`]s into a redacted [`ExportBatch`]
//! (feature `agent`).
//!
//! [`TraceBuilder`] owns an [`EventRedactor`], so every event is redacted
//! before it becomes a [`TraceEvent`]. Adjacent deltas of the same kind (text,
//! reasoning, or one call's arguments or output) are merged first and
//! redacted whole, which also catches a secret split across two deltas.
//!
//! Each event gets a sequence number and a stable id from
//! [`event_id`](crate::export::event_id), so building the same run twice
//! gives the same ids.

use std::time::{SystemTime, UNIX_EPOCH};

use cosmos_llm_tool::AgentEvent;
use serde_json::Value;

use crate::events::EventRedactor;
use crate::export::{ExportBatch, ObservationKind, TraceEvent};

/// Builds export batches from one run's events. See the [module docs](self).
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::events::EventRedactor;
/// use cosmos_llm_observe::trace::TraceBuilder;
/// use cosmos_llm_observe::{PayloadPolicy, Redactor};
/// use cosmos_llm_tool::AgentEvent;
///
/// let redactor = EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin());
/// let mut trace = TraceBuilder::new("run-1", redactor);
/// trace.push(&AgentEvent::TurnStarted { turn: 1 });
/// trace.push(&AgentEvent::TextDelta { text: "key sk-ant-api03-".into() });
/// trace.push(&AgentEvent::TextDelta { text: "abcdefghijklmnopqrstuvwxyz0123456789".into() });
/// let batch = trace.take_batch();
///
/// assert_eq!(batch.len(), 2); // the two deltas are one event
/// assert_eq!(batch.events()[1].body["text"], "key [REDACTED:anthropic]");
/// ```
#[derive(Debug)]
pub struct TraceBuilder {
    run_id: String,
    redactor: EventRedactor,
    seq: u64,
    attempt: u32,
    turn: u32,
    pending: Option<(AgentEvent, Option<u64>)>,
    out: Vec<TraceEvent>,
    clock: bool,
}

fn now_ms() -> Option<u64> {
    let d = SystemTime::now().duration_since(UNIX_EPOCH).ok()?;
    u64::try_from(d.as_millis()).ok()
}

/// Appends `next` to `pending` when both are deltas of the same stream.
fn merge(pending: &mut AgentEvent, next: &AgentEvent) -> bool {
    match (pending, next) {
        (AgentEvent::TextDelta { text: a }, AgentEvent::TextDelta { text: b })
        | (AgentEvent::ThinkingDelta { text: a }, AgentEvent::ThinkingDelta { text: b }) => {
            a.push_str(b);
            true
        }
        (
            AgentEvent::ToolCallArgsDelta {
                call_id: a,
                delta: x,
            },
            AgentEvent::ToolCallArgsDelta {
                call_id: b,
                delta: y,
            },
        )
        | (
            AgentEvent::ToolOutputDelta {
                call_id: a,
                chunk: x,
            },
            AgentEvent::ToolOutputDelta {
                call_id: b,
                chunk: y,
            },
        ) if a == b => {
            x.push_str(y);
            true
        }
        _ => false,
    }
}

fn is_delta(event: &AgentEvent) -> bool {
    matches!(
        event,
        AgentEvent::TextDelta { .. }
            | AgentEvent::ThinkingDelta { .. }
            | AgentEvent::ToolCallArgsDelta { .. }
            | AgentEvent::ToolOutputDelta { .. }
    )
}

fn call_id(event: &AgentEvent) -> Option<&str> {
    match event {
        AgentEvent::ToolCallStarted { call_id, .. }
        | AgentEvent::ToolCallArgsDelta { call_id, .. }
        | AgentEvent::ToolCallReady { call_id, .. }
        | AgentEvent::ToolCallTarget { call_id, .. }
        | AgentEvent::ToolInFlight { call_id, .. }
        | AgentEvent::ApprovalResolved { call_id, .. }
        | AgentEvent::ToolStarted { call_id }
        | AgentEvent::ToolOutputDelta { call_id, .. }
        | AgentEvent::ToolFinished { call_id, .. } => Some(call_id),
        AgentEvent::ApprovalRequested { request } => Some(&request.call_id),
        _ => None,
    }
}

impl TraceBuilder {
    /// A builder for run `run_id`, stamping events with the system clock.
    pub fn new(run_id: impl Into<String>, redactor: EventRedactor) -> Self {
        Self {
            run_id: run_id.into(),
            redactor,
            seq: 0,
            attempt: 1,
            turn: 0,
            pending: None,
            out: Vec::new(),
            clock: true,
        }
    }

    /// Leaves timestamps unset unless given with [`push_at`](Self::push_at),
    /// for output that is byte-for-byte repeatable.
    #[must_use]
    pub fn without_clock(mut self) -> Self {
        self.clock = false;
        self
    }

    /// The redactor, for its counts.
    pub fn redactor(&self) -> &EventRedactor {
        &self.redactor
    }

    /// Adds one event, stamped now.
    pub fn push(&mut self, event: &AgentEvent) {
        let at = if self.clock { now_ms() } else { None };
        self.push_at(event, at);
    }

    /// Adds one event that happened at `timestamp_ms` (Unix milliseconds).
    pub fn push_at(&mut self, event: &AgentEvent, timestamp_ms: Option<u64>) {
        if let Some((pending, _)) = &mut self.pending {
            if merge(pending, event) {
                return;
            }
        }
        self.flush();
        if is_delta(event) {
            self.pending = Some((event.clone(), timestamp_ms));
        } else {
            self.emit(event, timestamp_ms);
        }
    }

    /// Everything added so far, as a batch. Later events continue the same
    /// sequence.
    pub fn take_batch(&mut self) -> ExportBatch {
        self.flush();
        ExportBatch::redacted(std::mem::take(&mut self.out))
    }

    fn flush(&mut self) {
        if let Some((event, at)) = self.pending.take() {
            self.emit(&event, at);
        }
    }

    fn emit(&mut self, event: &AgentEvent, timestamp_ms: Option<u64>) {
        if let AgentEvent::TurnStarted { turn } = event {
            // RunRetry restarts turns at 1 for each attempt.
            if *turn <= self.turn {
                self.attempt += 1;
            }
            self.turn = *turn;
        }
        let (kind, observation_id) = self.observation(event);
        let redacted = self.redactor.redact_event(event);
        let body = serde_json::to_value(&redacted).unwrap_or(Value::Null);
        let event_type = body
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("unknown")
            .to_owned();
        let seq = self.seq;
        self.seq += 1;
        self.out.push(
            TraceEvent::new(
                self.run_id.clone(),
                seq,
                kind,
                observation_id,
                event_type,
                body,
            )
            .at(timestamp_ms),
        );
    }

    fn observation(&self, event: &AgentEvent) -> (ObservationKind, String) {
        let run = &self.run_id;
        if let Some(id) = call_id(event) {
            return (ObservationKind::Tool, format!("{run}/tool/{id}"));
        }
        match event {
            AgentEvent::TurnStarted { .. }
            | AgentEvent::TextDelta { .. }
            | AgentEvent::ThinkingDelta { .. }
            | AgentEvent::Usage { .. }
            | AgentEvent::TurnFinished { .. } => (
                ObservationKind::ModelCall,
                format!("{run}/{}/turn/{}", self.attempt, self.turn),
            ),
            _ => (ObservationKind::TaskRun, run.clone()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{PayloadPolicy, Redactor};
    use cosmos_llm_tool::ToolOutcome;
    use serde_json::json;

    fn run() -> Vec<AgentEvent> {
        vec![
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::TextDelta { text: "a".into() },
            AgentEvent::TextDelta { text: "b".into() },
            AgentEvent::ToolCallReady {
                call_id: "c1".into(),
                name: "read".into(),
                input: json!({"path": "/home/eve/notes"}),
                origin: cosmos_llm_tool::ToolOrigin::Native,
            },
            AgentEvent::ToolFinished {
                call_id: "c1".into(),
                result: ToolOutcome::text("ok"),
            },
            AgentEvent::TurnStarted { turn: 1 },
        ]
    }

    fn build() -> ExportBatch {
        let r = EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin());
        let mut t = TraceBuilder::new("run-9", r).without_clock();
        for e in run() {
            t.push(&e);
        }
        t.take_batch()
    }

    #[test]
    fn observations_follow_turns_tools_and_attempts() {
        let b = build();
        let obs: Vec<&str> = b
            .events()
            .iter()
            .map(|e| e.observation_id.as_str())
            .collect();
        assert_eq!(
            obs,
            [
                "run-9/1/turn/1",
                "run-9/1/turn/1",
                "run-9/tool/c1",
                "run-9/tool/c1",
                "run-9/2/turn/1"
            ]
        );
        assert_eq!(b.events()[1].body["text"], "ab");
        assert_eq!(b.events()[2].kind, ObservationKind::Tool);
        assert_eq!(b.events()[2].body["input"]["path"], "[REDACTED:local_path]");
    }
}
