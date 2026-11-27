//! Lifecycle marks and phase timing for one run: time to first token, first
//! visible output, tool occupancy, and where the time went.
//!
//! A [`RunTimeline`] is filled from the run's own [`AgentEvent`]s: every
//! event the loop emits passes through it. It is data only. Times are
//! microseconds since the run started, so a timeline serializes, compares
//! and replays without a clock. [`TimelineRecorder`] is the clock-holding
//! half the loop uses.
//!
//! # Marks
//!
//! A [`Mark`] is a point in time, stamped once. `first_*` marks keep the
//! first time they were seen; [`Mark::FinalizeStart`] and [`Mark::RunEnd`]
//! keep the last. Two of them are easy to get wrong:
//!
//! - **`first_token`** is the first delta that carries characters (text,
//!   reasoning or tool arguments). **`first_model_event`** is any frame at
//!   all, including the empty `thinking_delta` frames some providers stream
//!   before they say anything.
//! - **`first_visible_output`** is the first text or reasoning delta with
//!   characters in it, i.e. when the user stopped looking at an empty
//!   message. Frame arrival is already `first_model_event`.
//!
//! # Phases
//!
//! [`RunTimeline::phases`] splits the run into named [`Phase`]s. The
//! boundaries are versioned by [`RUN_PHASE_SCHEMA_VERSION`], stored on every
//! timeline, so rows built under different definitions are never averaged
//! together. Version 1:
//!
//! | Phase | From | To |
//! |---|---|---|
//! | `startup` | run start | `model_call_start` |
//! | `first_event_wait` | `model_call_start` | `first_model_event` |
//! | `stream_output` | `first_model_event` | `finalize_start`, minus tool and approval occupancy |
//! | `approval_wait` | union of approval intervals, clipped to the active window | |
//! | `tool_execution` | union of tool intervals, clipped to the active window | |
//! | `finalize` | `finalize_start` | `run_end` |
//!
//! Tool time is the **union** of intervals, not their sum: two parallel 1s
//! tools in a 1.5s window occupy 1.5s. See [`RunTimeline::tool_occupancy`].
//!
//! # Producer time
//!
//! Some protocols announce a tool only once it has finished, so arrival time
//! would place its start at its end. [`RunTimeline::observe_produced`] takes
//! the producer's own start time, which wins over arrival.
//!
//! # Examples
//!
//! ```rust
//! use std::time::Duration;
//! use cosmos_llm_tool::timeline::{Mark, PhaseName, RunTimeline};
//! use cosmos_llm_tool::AgentEvent;
//!
//! let ms = Duration::from_millis;
//! let mut t = RunTimeline::new();
//! t.observe_at(&AgentEvent::TurnStarted { turn: 1 }, ms(10));
//! t.observe_at(&AgentEvent::ThinkingDelta { text: String::new() }, ms(200));
//! t.observe_at(&AgentEvent::TextDelta { text: "Hi".into() }, ms(900));
//! t.seal(ms(1000));
//!
//! assert_eq!(t.mark(Mark::FirstModelEvent), Some(ms(200)));
//! assert_eq!(t.mark(Mark::FirstVisibleOutput), Some(ms(900)));
//! assert_eq!(t.time_to_first_token(), Some(ms(890)));
//! assert_eq!(t.bottleneck().unwrap().name, PhaseName::StreamOutput);
//! ```

use std::collections::BTreeMap;
use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::events::AgentEvent;

/// The version of the phase boundary definitions. Bump it whenever a
/// boundary in [`RunTimeline::phases`] changes meaning.
pub const RUN_PHASE_SCHEMA_VERSION: u32 = 1;

/// A named point in a run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Mark {
    /// The run began. Always zero.
    RunStart,
    /// The first model call started.
    ModelCallStart,
    /// The first frame of any kind arrived from the model.
    FirstModelEvent,
    /// The first delta that carries characters: text, reasoning or tool
    /// arguments.
    FirstToken,
    /// The first text or reasoning delta with characters in it.
    FirstVisibleOutput,
    /// The model began its first tool call.
    FirstToolCall,
    /// The first approved tool started executing.
    FirstToolStart,
    /// The first tool result arrived.
    FirstToolResult,
    /// The last turn ended; the run is wrapping up. Keeps the latest stamp.
    FinalizeStart,
    /// The run ended. Keeps the latest stamp.
    RunEnd,
}

impl Mark {
    /// Whether a later stamp replaces an earlier one.
    pub fn keeps_last(self) -> bool {
        matches!(self, Mark::FinalizeStart | Mark::RunEnd)
    }
}

/// A named slice of the run. See the [module docs](self) for boundaries.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum PhaseName {
    /// Before the first model call.
    Startup,
    /// Waiting for the model's first frame.
    FirstEventWait,
    /// The model streaming, or being waited on between turns.
    StreamOutput,
    /// Waiting for an approver.
    ApprovalWait,
    /// Tools executing.
    ToolExecution,
    /// After the last turn.
    Finalize,
}

/// One phase and how long it took.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Phase {
    /// Which phase.
    pub name: PhaseName,
    /// Its duration in microseconds.
    pub duration_us: u64,
}

impl Phase {
    /// The duration.
    pub fn duration(&self) -> Duration {
        Duration::from_micros(self.duration_us)
    }
}

/// How an occupancy figure was computed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum OccupancyMethod {
    /// The union of intervals, each clipped to the window; an interval still
    /// open ends at the window's end.
    IntervalUnionClippedV1,
}

/// Wall-clock time some kind of work occupied.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Occupancy {
    /// Microseconds occupied.
    pub duration_us: u64,
    /// How it was computed.
    pub method: OccupancyMethod,
}

/// One span of work: a tool call or an approval wait.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Interval {
    /// The call it belongs to.
    pub call_id: String,
    /// When it began, in microseconds since the run started.
    pub start_us: u64,
    /// When it ended; `None` while it is still open.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_us: Option<u64>,
}

/// Marks and work intervals for one run. See the [module docs](self).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RunTimeline {
    /// [`RUN_PHASE_SCHEMA_VERSION`] when the timeline was built.
    pub schema_version: u32,
    /// Each mark seen, in microseconds since the run started.
    #[serde(default)]
    pub marks: BTreeMap<Mark, u64>,
    /// Tool executions, in the order they started.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tools: Vec<Interval>,
    /// Approval waits, in the order they started.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub approvals: Vec<Interval>,
    /// The phase the run was in at its latest event: where a hung run
    /// stalled.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_phase: Option<PhaseName>,
    /// The latest event, in microseconds since the run started.
    #[serde(default)]
    pub last_event_us: u64,
}

impl Default for RunTimeline {
    fn default() -> Self {
        Self::new()
    }
}

fn us(d: Duration) -> u64 {
    u64::try_from(d.as_micros()).unwrap_or(u64::MAX)
}

impl RunTimeline {
    /// An empty timeline with `run_start` at zero.
    pub fn new() -> Self {
        Self {
            schema_version: RUN_PHASE_SCHEMA_VERSION,
            marks: BTreeMap::from([(Mark::RunStart, 0)]),
            tools: Vec::new(),
            approvals: Vec::new(),
            last_phase: Some(PhaseName::Startup),
            last_event_us: 0,
        }
    }

    /// Stamps `mark` at `at`, honouring [`Mark::keeps_last`].
    pub fn stamp(&mut self, mark: Mark, at: Duration) {
        let at = us(at);
        if mark.keeps_last() {
            self.marks.insert(mark, at);
        } else {
            self.marks.entry(mark).or_insert(at);
        }
    }

    /// When `mark` was stamped.
    pub fn mark(&self, mark: Mark) -> Option<Duration> {
        self.marks.get(&mark).copied().map(Duration::from_micros)
    }

    /// Feeds one event that arrived at `at`.
    pub fn observe_at(&mut self, event: &AgentEvent, at: Duration) {
        self.observe_produced(event, at, None);
    }

    /// Feeds one event that arrived at `arrival`, whose producer says its
    /// work began at `produced`. The producer's time wins for marks and for
    /// the start of a tool interval.
    pub fn observe_produced(
        &mut self,
        event: &AgentEvent,
        arrival: Duration,
        produced: Option<Duration>,
    ) {
        let at = produced.unwrap_or(arrival);
        let at_us = us(at);
        self.last_event_us = self.last_event_us.max(us(arrival));
        match event {
            AgentEvent::TurnStarted { .. } => {
                self.stamp(Mark::ModelCallStart, at);
                self.set_phase(if self.marks.contains_key(&Mark::FirstModelEvent) {
                    PhaseName::StreamOutput
                } else {
                    PhaseName::FirstEventWait
                });
            }
            AgentEvent::TextDelta { text } | AgentEvent::ThinkingDelta { text } => {
                self.model_event(at);
                if !text.is_empty() {
                    self.stamp(Mark::FirstToken, at);
                    self.stamp(Mark::FirstVisibleOutput, at);
                }
            }
            AgentEvent::ToolCallStarted { .. } => {
                self.model_event(at);
                self.stamp(Mark::FirstToolCall, at);
            }
            AgentEvent::ToolCallArgsDelta { delta, .. } => {
                self.model_event(at);
                if !delta.is_empty() {
                    self.stamp(Mark::FirstToken, at);
                }
            }
            AgentEvent::Usage { .. }
            | AgentEvent::ThinkingTokens { .. }
            | AgentEvent::ToolCallTarget { .. } => self.model_event(at),
            // A foreign agent's call that is already running: called and
            // started at once.
            AgentEvent::ToolInFlight { call_id, .. } => {
                self.model_event(at);
                self.stamp(Mark::FirstToolCall, at);
                self.stamp(Mark::FirstToolStart, at);
                open(&mut self.tools, call_id, at_us);
                self.set_phase(PhaseName::ToolExecution);
            }
            AgentEvent::ApprovalRequested { request } => {
                open(&mut self.approvals, &request.call_id, at_us);
                self.set_phase(PhaseName::ApprovalWait);
            }
            AgentEvent::ApprovalResolved { call_id, .. } => {
                close(&mut self.approvals, call_id, us(arrival));
                self.settle();
            }
            AgentEvent::ToolStarted { call_id } => {
                self.stamp(Mark::FirstToolStart, at);
                open(&mut self.tools, call_id, at_us);
                self.set_phase(PhaseName::ToolExecution);
            }
            AgentEvent::ToolFinished { call_id, .. } => {
                self.stamp(Mark::FirstToolResult, arrival);
                if let Some(start) = produced {
                    // Reported after the fact: the whole span in one event.
                    if !self.tools.iter().any(|i| i.call_id == *call_id) {
                        self.stamp(Mark::FirstToolStart, start);
                        open(&mut self.tools, call_id, us(start));
                    }
                }
                close(&mut self.tools, call_id, us(arrival));
                self.settle();
            }
            AgentEvent::TurnFinished { .. } => {
                self.stamp(Mark::FinalizeStart, arrival);
                self.set_phase(PhaseName::Finalize);
            }
            AgentEvent::Error { .. } => {
                self.stamp(Mark::FinalizeStart, arrival);
                self.set_phase(PhaseName::Finalize);
            }
            _ => {}
        }
    }

    /// Ends the run at `at`. Intervals still open are clipped there.
    pub fn seal(&mut self, at: Duration) {
        self.last_event_us = self.last_event_us.max(us(at));
        if !self.marks.contains_key(&Mark::FinalizeStart) {
            self.stamp(Mark::FinalizeStart, at);
        }
        self.stamp(Mark::RunEnd, at);
        self.set_phase(PhaseName::Finalize);
    }

    fn model_event(&mut self, at: Duration) {
        self.stamp(Mark::FirstModelEvent, at);
        if !self.has_open() {
            self.set_phase(PhaseName::StreamOutput);
        }
    }

    fn set_phase(&mut self, phase: PhaseName) {
        self.last_phase = Some(phase);
    }

    /// After an interval closes: stay in whatever is still open.
    fn settle(&mut self) {
        let phase = if open_count(&self.tools) > 0 {
            PhaseName::ToolExecution
        } else if open_count(&self.approvals) > 0 {
            PhaseName::ApprovalWait
        } else {
            PhaseName::StreamOutput
        };
        self.set_phase(phase);
    }

    fn has_open(&self) -> bool {
        open_count(&self.tools) + open_count(&self.approvals) > 0
    }

    fn get(&self, mark: Mark) -> Option<u64> {
        self.marks.get(&mark).copied()
    }

    /// The end of the observed run: `run_end`, else the latest event.
    fn end_us(&self) -> u64 {
        self.get(Mark::RunEnd).unwrap_or(self.last_event_us)
    }

    /// The window in which the model and its tools were active:
    /// `first_model_event` to `finalize_start` (or the end so far).
    fn active_window(&self) -> Option<(u64, u64)> {
        let start = self.get(Mark::FirstModelEvent)?;
        let end = self
            .get(Mark::FinalizeStart)
            .unwrap_or_else(|| self.end_us());
        Some((start, end.max(start)))
    }

    /// Time from the first model call to the first token.
    pub fn time_to_first_token(&self) -> Option<Duration> {
        between(self.get(Mark::ModelCallStart), self.get(Mark::FirstToken))
    }

    /// Time from the run's start to the first visible output.
    pub fn time_to_first_visible_output(&self) -> Option<Duration> {
        between(Some(0), self.get(Mark::FirstVisibleOutput))
    }

    /// The run's duration so far.
    pub fn total(&self) -> Duration {
        Duration::from_micros(self.end_us())
    }

    /// Tool time inside the active window, as an interval union.
    pub fn tool_occupancy(&self) -> Occupancy {
        self.occupancy(&self.tools)
    }

    /// Approval waiting time inside the active window, as an interval union.
    pub fn approval_occupancy(&self) -> Occupancy {
        self.occupancy(&self.approvals)
    }

    fn occupancy(&self, intervals: &[Interval]) -> Occupancy {
        let duration_us = match self.active_window() {
            Some((start, end)) => union_within(intervals.iter(), start, end, self.end_us()),
            None => 0,
        };
        Occupancy {
            duration_us,
            method: OccupancyMethod::IntervalUnionClippedV1,
        }
    }

    /// Each phase whose boundaries were observed, in run order.
    pub fn phases(&self) -> Vec<Phase> {
        let mut out = Vec::new();
        let mut push = |name, duration_us| out.push(Phase { name, duration_us });
        let start = self.get(Mark::ModelCallStart);
        if let Some(d) = start {
            push(PhaseName::Startup, d);
        }
        if let Some(d) = between(start, self.get(Mark::FirstModelEvent)) {
            push(PhaseName::FirstEventWait, us(d));
        }
        if let Some((from, to)) = self.active_window() {
            let busy = union_within(
                self.tools.iter().chain(&self.approvals),
                from,
                to,
                self.end_us(),
            );
            push(PhaseName::StreamOutput, (to - from).saturating_sub(busy));
            if !self.approvals.is_empty() {
                push(
                    PhaseName::ApprovalWait,
                    self.approval_occupancy().duration_us,
                );
            }
            if !self.tools.is_empty() {
                push(PhaseName::ToolExecution, self.tool_occupancy().duration_us);
            }
        }
        if let Some(d) = between(self.get(Mark::FinalizeStart), self.get(Mark::RunEnd)) {
            push(PhaseName::Finalize, us(d));
        }
        out
    }

    /// The longest phase. Ties go to the earlier one.
    pub fn bottleneck(&self) -> Option<Phase> {
        self.phases().into_iter().reduce(|best, p| {
            if p.duration_us > best.duration_us {
                p
            } else {
                best
            }
        })
    }

    /// The phase the run was in at its latest event.
    pub fn last_phase(&self) -> Option<PhaseName> {
        self.last_phase
    }
}

fn between(from: Option<u64>, to: Option<u64>) -> Option<Duration> {
    Some(Duration::from_micros(to?.saturating_sub(from?)))
}

fn open(intervals: &mut Vec<Interval>, call_id: &str, at: u64) {
    if intervals
        .iter()
        .any(|i| i.call_id == call_id && i.end_us.is_none())
    {
        return;
    }
    intervals.push(Interval {
        call_id: call_id.to_owned(),
        start_us: at,
        end_us: None,
    });
}

fn close(intervals: &mut [Interval], call_id: &str, at: u64) {
    if let Some(i) = intervals
        .iter_mut()
        .rev()
        .find(|i| i.call_id == call_id && i.end_us.is_none())
    {
        i.end_us = Some(at.max(i.start_us));
    }
}

fn open_count(intervals: &[Interval]) -> usize {
    intervals.iter().filter(|i| i.end_us.is_none()).count()
}

/// The union of `intervals` clipped to `[start, end]`. An open interval ends
/// at `open_end`.
fn union_within<'a>(
    intervals: impl Iterator<Item = &'a Interval>,
    start: u64,
    end: u64,
    open_end: u64,
) -> u64 {
    let mut clipped: Vec<(u64, u64)> = intervals
        .map(|i| (i.start_us.max(start), i.end_us.unwrap_or(open_end).min(end)))
        .filter(|(s, e)| e > s)
        .collect();
    clipped.sort_unstable();
    let mut total = 0;
    let mut cursor = 0;
    for (s, e) in clipped {
        let s = s.max(cursor);
        if e > s {
            total += e - s;
            cursor = e;
        }
    }
    total
}

/// The clock half of a timeline: stamps each event with the time since the
/// recorder was made.
///
/// Uses `tokio::time::Instant`, so a test with a paused clock gets exact
/// durations.
#[derive(Debug, Clone)]
pub struct TimelineRecorder {
    start: tokio::time::Instant,
    timeline: RunTimeline,
}

impl Default for TimelineRecorder {
    fn default() -> Self {
        Self::new()
    }
}

impl TimelineRecorder {
    /// Starts the clock now.
    pub fn new() -> Self {
        Self {
            start: tokio::time::Instant::now(),
            timeline: RunTimeline::new(),
        }
    }

    /// Time since the recorder was made.
    pub fn elapsed(&self) -> Duration {
        self.start.elapsed()
    }

    /// Feeds one event, stamped now.
    pub fn observe(&mut self, event: &AgentEvent) {
        let at = self.elapsed();
        self.timeline.observe_at(event, at);
    }

    /// Stamps `mark` now.
    pub fn stamp(&mut self, mark: Mark) {
        let at = self.elapsed();
        self.timeline.stamp(mark, at);
    }

    /// The timeline so far.
    pub fn timeline(&self) -> &RunTimeline {
        &self.timeline
    }

    /// Seals the timeline now and returns it.
    pub fn finish(&mut self) -> RunTimeline {
        let at = self.elapsed();
        self.timeline.seal(at);
        self.timeline.clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::events::ToolOutcome;

    fn ms(n: u64) -> Duration {
        Duration::from_millis(n)
    }

    fn started(id: &str) -> AgentEvent {
        AgentEvent::ToolStarted { call_id: id.into() }
    }

    fn finished(id: &str) -> AgentEvent {
        AgentEvent::ToolFinished {
            call_id: id.into(),
            result: ToolOutcome::text("ok"),
        }
    }

    #[test]
    fn overlapping_tools_occupy_their_union() {
        let mut t = RunTimeline::new();
        t.observe_at(&AgentEvent::TurnStarted { turn: 1 }, ms(0));
        t.observe_at(&AgentEvent::TextDelta { text: "go".into() }, ms(0));
        // Two 1s tools, overlapping by half, inside a 1.5s window.
        t.observe_at(&started("a"), ms(0));
        t.observe_at(&started("b"), ms(500));
        t.observe_at(&finished("a"), ms(1000));
        t.observe_at(&finished("b"), ms(1500));
        t.observe_at(
            &AgentEvent::TurnFinished {
                turn: 1,
                stop: crate::events::TurnStop::EndTurn,
            },
            ms(1500),
        );
        t.seal(ms(1500));

        let occ = t.tool_occupancy();
        assert_eq!(occ.duration_us, 1_500_000, "not the 2s sum");
        assert_eq!(occ.method, OccupancyMethod::IntervalUnionClippedV1);
        let tools = t
            .phases()
            .into_iter()
            .find(|p| p.name == PhaseName::ToolExecution)
            .unwrap();
        assert_eq!(tools.duration(), ms(1500));
        assert_eq!(t.bottleneck().unwrap().name, PhaseName::ToolExecution);
    }

    #[test]
    fn empty_thinking_deltas_are_not_visible_output() {
        let mut t = RunTimeline::new();
        t.observe_at(&AgentEvent::TurnStarted { turn: 1 }, ms(5));
        for i in 0..5 {
            t.observe_at(
                &AgentEvent::ThinkingDelta {
                    text: String::new(),
                },
                ms(100 + i * 100),
            );
        }
        t.observe_at(&AgentEvent::TextDelta { text: "Hi".into() }, ms(800));

        assert_eq!(t.mark(Mark::FirstModelEvent), Some(ms(100)));
        assert_eq!(t.mark(Mark::FirstToken), Some(ms(800)));
        assert_eq!(t.mark(Mark::FirstVisibleOutput), Some(ms(800)));
        assert_eq!(t.time_to_first_token(), Some(ms(795)));
        assert_eq!(t.time_to_first_visible_output(), Some(ms(800)));
    }

    #[test]
    fn tool_arguments_are_a_token_but_not_visible() {
        let mut t = RunTimeline::new();
        t.observe_at(&AgentEvent::TurnStarted { turn: 1 }, ms(0));
        t.observe_at(
            &AgentEvent::ToolCallStarted {
                call_id: "a".into(),
                name: "read".into(),
                origin: crate::ToolOrigin::Native,
            },
            ms(10),
        );
        t.observe_at(
            &AgentEvent::ToolCallArgsDelta {
                call_id: "a".into(),
                delta: "{}".into(),
            },
            ms(20),
        );
        assert_eq!(t.mark(Mark::FirstToolCall), Some(ms(10)));
        assert_eq!(t.mark(Mark::FirstToken), Some(ms(20)));
        assert_eq!(t.mark(Mark::FirstVisibleOutput), None);
    }

    #[test]
    fn producer_time_wins_for_a_tool_reported_after_it_ended() {
        let mut t = RunTimeline::new();
        t.observe_at(&AgentEvent::TurnStarted { turn: 1 }, ms(0));
        t.observe_at(&AgentEvent::TextDelta { text: "x".into() }, ms(0));
        // Announced only at its end (2s), but the producer says it began at 1s.
        t.observe_produced(&finished("a"), ms(2000), Some(ms(1000)));
        t.seal(ms(2000));
        assert_eq!(t.mark(Mark::FirstToolStart), Some(ms(1000)));
        assert_eq!(t.tool_occupancy().duration_us, 1_000_000);
    }

    #[test]
    fn a_stalled_run_reports_where_it_stopped() {
        let mut t = RunTimeline::new();
        assert_eq!(t.last_phase(), Some(PhaseName::Startup));
        t.observe_at(&AgentEvent::TurnStarted { turn: 1 }, ms(0));
        assert_eq!(t.last_phase(), Some(PhaseName::FirstEventWait));
        t.observe_at(&AgentEvent::TextDelta { text: "x".into() }, ms(10));
        t.observe_at(&started("a"), ms(20));
        assert_eq!(t.last_phase(), Some(PhaseName::ToolExecution));
        // Still open: occupancy runs to the latest event.
        t.observe_at(
            &AgentEvent::ToolOutputDelta {
                call_id: "a".into(),
                chunk: "..".into(),
            },
            ms(520),
        );
        assert_eq!(t.tool_occupancy().duration_us, 500_000);
        t.observe_at(&finished("a"), ms(600));
        assert_eq!(t.last_phase(), Some(PhaseName::StreamOutput));
    }

    #[test]
    fn phases_partition_the_run() {
        let mut t = RunTimeline::new();
        t.observe_at(&AgentEvent::TurnStarted { turn: 1 }, ms(100));
        t.observe_at(&AgentEvent::TextDelta { text: "x".into() }, ms(300));
        t.observe_at(&started("a"), ms(400));
        t.observe_at(&finished("a"), ms(700));
        t.observe_at(
            &AgentEvent::TurnFinished {
                turn: 1,
                stop: crate::events::TurnStop::EndTurn,
            },
            ms(900),
        );
        t.seal(ms(1000));
        let phases = t.phases();
        let sum: u64 = phases.iter().map(|p| p.duration_us).sum();
        assert_eq!(Duration::from_micros(sum), t.total());
        let names: Vec<_> = phases.iter().map(|p| p.name).collect();
        assert_eq!(
            names,
            [
                PhaseName::Startup,
                PhaseName::FirstEventWait,
                PhaseName::StreamOutput,
                PhaseName::ToolExecution,
                PhaseName::Finalize
            ]
        );
        assert_eq!(phases[2].duration(), ms(300));
    }

    #[test]
    fn first_marks_keep_the_first_and_finalize_keeps_the_last() {
        let mut t = RunTimeline::new();
        t.stamp(Mark::FirstToken, ms(5));
        t.stamp(Mark::FirstToken, ms(9));
        t.stamp(Mark::FinalizeStart, ms(5));
        t.stamp(Mark::FinalizeStart, ms(9));
        assert_eq!(t.mark(Mark::FirstToken), Some(ms(5)));
        assert_eq!(t.mark(Mark::FinalizeStart), Some(ms(9)));
    }
}
