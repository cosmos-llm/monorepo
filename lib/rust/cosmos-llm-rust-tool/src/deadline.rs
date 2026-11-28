//! Deadlines on a multi-step run, and returning the best result so far.
//!
//! [`Deadlines`] is data: a `total` for the whole run, a `per_step` budget
//! re-armed when each model turn starts, and an `idle` limit on silence,
//! reset by every chunk the model streams. `idle` bounds quiet periods, not
//! runtime: a slow, steady stream never trips it. It is separate from the
//! transport's read timeout, which is per request.
//!
//! The agent loop races every model read, approval wait and tool call
//! against them ([`AgentLoop::with_deadlines`](crate::AgentLoop::with_deadlines)).
//! A deadline does not fail the run. It stops it the way an interrupt does,
//! keeping what was already streamed and closing calls still in flight, and
//! returns `Ok` with [`StopReason::TimedOut`](crate::StopReason::TimedOut) and
//! the [`DeadlineHit`]: the last text is the best result so far, labelled as
//! timed out, never as finished.
//!
//! For modules that produce candidates round by round (best-of-n, refine,
//! critique), [`run_rounds`] races each round against the same deadlines
//! and returns the best candidate so far with a [`RoundsStatus`], instead of
//! raising. A round cut off by a deadline is dropped on the spot, so
//! cleanup is bounded by the round's own drop.
//!
//! Times come from `tokio::time`, so tests run on a paused clock.
//!
//! ```
//! use std::time::Duration;
//! use cosmos_llm_tool::deadline::Deadlines;
//!
//! let d = Deadlines::new()
//!     .total(Duration::from_secs(600))
//!     .idle(Duration::from_secs(60));
//! assert_eq!(d.total_ms, Some(600_000));
//! assert!(d.per_step_ms.is_none());
//! ```

use std::future::Future;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

/// Time limits for a run. Each is optional; none means no limit.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Deadlines {
    /// The whole run, in milliseconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_ms: Option<u64>,
    /// Each step (model turn and the tools it calls), re-armed when the
    /// step starts.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub per_step_ms: Option<u64>,
    /// Silence from the model: reset by every streamed chunk.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idle_ms: Option<u64>,
}

fn ms(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}

impl Deadlines {
    /// No limits.
    pub fn new() -> Self {
        Self::default()
    }

    /// Sets the total limit.
    #[must_use]
    pub fn total(mut self, limit: Duration) -> Self {
        self.total_ms = Some(ms(limit));
        self
    }

    /// Sets the per-step limit.
    #[must_use]
    pub fn per_step(mut self, limit: Duration) -> Self {
        self.per_step_ms = Some(ms(limit));
        self
    }

    /// Sets the idle limit.
    #[must_use]
    pub fn idle(mut self, limit: Duration) -> Self {
        self.idle_ms = Some(ms(limit));
        self
    }

    /// Whether any limit is set.
    pub fn is_set(&self) -> bool {
        self.total_ms.is_some() || self.per_step_ms.is_some() || self.idle_ms.is_some()
    }
}

/// Which limit passed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum DeadlineKind {
    /// [`Deadlines::total_ms`].
    Total,
    /// [`Deadlines::per_step_ms`].
    PerStep,
    /// [`Deadlines::idle_ms`].
    Idle,
}

impl DeadlineKind {
    /// The `snake_case` name.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Total => "total",
            Self::PerStep => "per_step",
            Self::Idle => "idle",
        }
    }

    /// The [`Deadlines`] field that sets it (`total_ms`, `per_step_ms`,
    /// `idle_ms`), for a message that says which setting to raise.
    pub fn field(self) -> &'static str {
        match self {
            Self::Total => "total_ms",
            Self::PerStep => "per_step_ms",
            Self::Idle => "idle_ms",
        }
    }
}

/// A deadline that passed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DeadlineHit {
    /// Which one.
    pub kind: DeadlineKind,
    /// Its limit, in milliseconds.
    pub limit_ms: u64,
}

impl DeadlineHit {
    /// A hit on `kind` with `limit_ms`.
    pub fn new(kind: DeadlineKind, limit_ms: u64) -> Self {
        Self { kind, limit_ms }
    }

    /// One line for a person or the model.
    pub fn describe(&self) -> String {
        let what = match self.kind {
            DeadlineKind::Total => "the run's time limit",
            DeadlineKind::PerStep => "the step's time limit",
            DeadlineKind::Idle => "the limit on silence from the model",
        };
        format!("{what} ({} ms) passed", self.limit_ms)
    }
}

/// The clock-holding half of [`Deadlines`] for one run.
#[derive(Debug, Clone)]
pub struct DeadlineClock {
    deadlines: Deadlines,
    run_start: Instant,
    step_start: Instant,
}

impl DeadlineClock {
    /// Starts the run's clock now.
    pub fn start(deadlines: Deadlines) -> Self {
        let now = Instant::now();
        Self {
            deadlines,
            run_start: now,
            step_start: now,
        }
    }

    /// The limits.
    pub fn deadlines(&self) -> &Deadlines {
        &self.deadlines
    }

    /// Re-arms the per-step limit.
    pub fn start_step(&mut self) {
        self.step_start = Instant::now();
    }

    /// The earliest limit, counting `idle` from `last_activity` when given.
    fn earliest(&self, last_activity: Option<Instant>) -> Option<(Instant, DeadlineHit)> {
        let d = &self.deadlines;
        let candidates = [
            d.total_ms.map(|l| (self.run_start, DeadlineKind::Total, l)),
            d.per_step_ms
                .map(|l| (self.step_start, DeadlineKind::PerStep, l)),
            d.idle_ms
                .zip(last_activity)
                .map(|(l, at)| (at, DeadlineKind::Idle, l)),
        ];
        candidates
            .into_iter()
            .flatten()
            .map(|(from, kind, limit)| {
                (
                    from + Duration::from_millis(limit),
                    DeadlineHit::new(kind, limit),
                )
            })
            .min_by_key(|(at, _)| *at)
    }

    /// The limit that has already passed, if any (idle not counted).
    pub fn expired(&self) -> Option<DeadlineHit> {
        self.earliest(None)
            .filter(|(at, _)| *at <= Instant::now())
            .map(|(_, hit)| hit)
    }

    /// Time left before the sooner of the total and per-step limits, and
    /// which one it is (idle not counted). Zero once it has passed; `None`
    /// with neither set.
    ///
    /// For bounding a wait the run does not stream through, such as polling
    /// a media job: `cosmos_llm::media::WaitOptions::bounded_by(left,
    /// format!("deadlines.{}", kind.field()))`.
    pub fn remaining(&self) -> Option<(Duration, DeadlineKind)> {
        self.earliest(None)
            .map(|(at, hit)| (at.saturating_duration_since(Instant::now()), hit.kind))
    }

    /// Resolves when the earliest limit passes; never, with none set.
    /// `last_activity` is when the model last sent anything, for `idle`;
    /// `None` leaves `idle` out (tool calls and approvals).
    pub fn wait(&self, last_activity: Option<Instant>) -> impl Future<Output = DeadlineHit> {
        let next = self.earliest(last_activity);
        async move {
            match next {
                Some((at, hit)) => {
                    tokio::time::sleep_until(at).await;
                    hit
                }
                None => std::future::pending().await,
            }
        }
    }
}

/// A scored result from one round.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Candidate<T> {
    /// The round that produced it, from 1.
    pub round: u32,
    /// Higher is better.
    pub score: f64,
    /// The result.
    pub value: T,
}

impl<T> Candidate<T> {
    /// A candidate.
    pub fn new(round: u32, score: f64, value: T) -> Self {
        Self {
            round,
            score,
            value,
        }
    }
}

/// Keeps the best candidate offered so far; on a tie, the earlier one.
#[derive(Debug, Clone, PartialEq)]
pub struct BestSoFar<T> {
    best: Option<Candidate<T>>,
}

impl<T> Default for BestSoFar<T> {
    fn default() -> Self {
        Self { best: None }
    }
}

impl<T> BestSoFar<T> {
    /// Nothing yet.
    pub fn new() -> Self {
        Self::default()
    }

    /// Offers a candidate; returns whether it is now the best.
    pub fn offer(&mut self, candidate: Candidate<T>) -> bool {
        let better = self
            .best
            .as_ref()
            .map_or(true, |b| candidate.score > b.score);
        if better {
            self.best = Some(candidate);
        }
        better
    }

    /// The best so far.
    pub fn best(&self) -> Option<&Candidate<T>> {
        self.best.as_ref()
    }

    /// Takes the best out.
    pub fn into_best(self) -> Option<Candidate<T>> {
        self.best
    }
}

/// How a run of rounds ended. One per run: the first cause wins.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum RoundsStatus {
    /// Every round ran, or a round said it was done.
    Completed,
    /// A deadline passed; `best` is the best before it.
    TimedOut,
    /// The cancellation token fired; `best` is the best before it.
    Interrupted,
}

/// What a round returns.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct RoundResult<T> {
    /// The round's candidate, if it produced one.
    pub candidate: Option<(f64, T)>,
    /// Stop after this round: the result converged.
    pub done: bool,
}

impl<T> RoundResult<T> {
    /// A scored result; carry on.
    pub fn scored(score: f64, value: T) -> Self {
        Self {
            candidate: Some((score, value)),
            done: false,
        }
    }

    /// Marks this as the last round.
    #[must_use]
    pub fn and_stop(mut self) -> Self {
        self.done = true;
        self
    }
}

/// The result of [`run_rounds`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RoundsOutcome<T> {
    /// How it ended.
    pub status: RoundsStatus,
    /// The best candidate from the rounds that finished.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub best: Option<Candidate<T>>,
    /// Rounds that finished.
    pub rounds: u32,
    /// The deadline that ended it, for `timed_out`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deadline: Option<DeadlineHit>,
}

/// Runs up to `max_rounds` rounds, racing each against `deadlines` (`total`
/// for the whole run, `per_step` for each round; `idle` does not apply) and
/// `cancel`, and returns the best candidate so far instead of failing.
///
/// `round(n, best)` runs round `n` (from 1) and sees the best so far. A
/// round cut off by a deadline or the token is dropped, and its candidate
/// never counts.
///
/// # Examples
///
/// ```
/// use std::time::Duration;
/// use cosmos_llm_tool::deadline::{run_rounds, Deadlines, RoundResult, RoundsStatus};
/// use tokio_util::sync::CancellationToken;
///
/// # tokio_test::block_on(async {
/// let out = run_rounds(&Deadlines::new(), &CancellationToken::new(), 3, |n, _| async move {
///     RoundResult::scored(f64::from(n), format!("draft {n}"))
/// })
/// .await;
/// assert_eq!(out.status, RoundsStatus::Completed);
/// assert_eq!(out.best.unwrap().value, "draft 3");
/// # })
/// ```
pub async fn run_rounds<T, F, Fut>(
    deadlines: &Deadlines,
    cancel: &CancellationToken,
    max_rounds: u32,
    mut round: F,
) -> RoundsOutcome<T>
where
    F: FnMut(u32, Option<&Candidate<T>>) -> Fut,
    Fut: Future<Output = RoundResult<T>>,
{
    let mut clock = DeadlineClock::start(*deadlines);
    let mut best = BestSoFar::new();
    let mut rounds = 0;
    let end = |status, best: BestSoFar<T>, rounds, deadline| RoundsOutcome {
        status,
        best: best.into_best(),
        rounds,
        deadline,
    };
    for n in 1..=max_rounds {
        if cancel.is_cancelled() {
            return end(RoundsStatus::Interrupted, best, rounds, None);
        }
        if let Some(hit) = clock.expired() {
            return end(RoundsStatus::TimedOut, best, rounds, Some(hit));
        }
        clock.start_step();
        let step = round(n, best.best());
        let result = tokio::select! {
            biased;
            () = cancel.cancelled() => return end(RoundsStatus::Interrupted, best, rounds, None),
            hit = clock.wait(None) => return end(RoundsStatus::TimedOut, best, rounds, Some(hit)),
            result = step => result,
        };
        rounds = n;
        if let Some((score, value)) = result.candidate {
            best.offer(Candidate::new(n, score, value));
        }
        if result.done {
            break;
        }
    }
    end(RoundsStatus::Completed, best, rounds, None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn remaining_is_the_sooner_of_total_and_per_step() {
        assert!(
            DeadlineClock::start(Deadlines::new().idle(Duration::from_secs(1)))
                .remaining()
                .is_none()
        );
        let mut clock = DeadlineClock::start(
            Deadlines::new()
                .total(Duration::from_secs(100))
                .per_step(Duration::from_secs(30)),
        );
        tokio::time::sleep(Duration::from_secs(10)).await;
        assert_eq!(
            clock.remaining(),
            Some((Duration::from_secs(20), DeadlineKind::PerStep))
        );
        tokio::time::sleep(Duration::from_secs(70)).await;
        clock.start_step();
        assert_eq!(
            clock.remaining(),
            Some((Duration::from_secs(20), DeadlineKind::Total))
        );
        tokio::time::sleep(Duration::from_secs(30)).await;
        assert_eq!(
            clock.remaining(),
            Some((Duration::ZERO, DeadlineKind::Total))
        );
        assert_eq!(DeadlineKind::PerStep.field(), "per_step_ms");
    }

    #[tokio::test(start_paused = true)]
    async fn a_critique_that_hits_total_after_round_two_returns_round_two() {
        let d = Deadlines::new().total(Duration::from_millis(2_500));
        let scores = [0.4, 0.9, 0.95];
        let out = run_rounds(&d, &CancellationToken::new(), 3, |n, best| {
            // Round 3 would be the best, but takes too long.
            let wait = if n == 3 { 10_000 } else { 1_000 };
            let prior = best.map(|b| b.round);
            async move {
                tokio::time::sleep(Duration::from_millis(wait)).await;
                let _ = prior;
                RoundResult::scored(scores[n as usize - 1], format!("round {n}"))
            }
        })
        .await;
        assert_eq!(out.status, RoundsStatus::TimedOut);
        assert_eq!(out.rounds, 2);
        let best = out.best.unwrap();
        assert_eq!((best.round, best.value.as_str()), (2, "round 2"));
        assert_eq!(out.deadline.unwrap().kind, DeadlineKind::Total);
    }

    #[tokio::test(start_paused = true)]
    async fn per_step_is_re_armed_each_round() {
        let d = Deadlines::new().per_step(Duration::from_millis(1_500));
        let out = run_rounds(&d, &CancellationToken::new(), 4, |n, _| async move {
            tokio::time::sleep(Duration::from_millis(1_000)).await;
            RoundResult::scored(1.0, n)
        })
        .await;
        assert_eq!(out.status, RoundsStatus::Completed);
        assert_eq!(out.rounds, 4);
        // Ties keep the first.
        assert_eq!(out.best.unwrap().value, 1);
    }

    #[tokio::test(start_paused = true)]
    async fn cancelling_returns_the_best_so_far_as_interrupted() {
        let cancel = CancellationToken::new();
        let c = cancel.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(1_500)).await;
            c.cancel();
            c.cancel(); // idempotent
        });
        let out = run_rounds(&Deadlines::new(), &cancel, 5, |n, _| async move {
            tokio::time::sleep(Duration::from_millis(1_000)).await;
            RoundResult::scored(f64::from(n), n)
        })
        .await;
        assert_eq!(out.status, RoundsStatus::Interrupted);
        assert_eq!(out.best.unwrap().value, 1);
        assert!(out.deadline.is_none());
    }

    #[tokio::test(start_paused = true)]
    async fn a_round_can_end_the_run_early() {
        let out = run_rounds(
            &Deadlines::new(),
            &CancellationToken::new(),
            9,
            |n, _| async move {
                let r = RoundResult::scored(0.5, n);
                if n == 2 {
                    r.and_stop()
                } else {
                    r
                }
            },
        )
        .await;
        assert_eq!((out.status, out.rounds), (RoundsStatus::Completed, 2));
    }

    #[tokio::test(start_paused = true)]
    async fn the_clock_picks_the_earliest_limit() {
        let d = Deadlines::new()
            .total(Duration::from_secs(10))
            .per_step(Duration::from_secs(3))
            .idle(Duration::from_secs(1));
        let mut clock = DeadlineClock::start(d);
        let hit = clock.wait(None).await;
        assert_eq!(hit.kind, DeadlineKind::PerStep);
        assert_eq!(clock.expired().unwrap().kind, DeadlineKind::PerStep);
        clock.start_step();
        assert!(clock.expired().is_none());
        let hit = clock.wait(Some(Instant::now())).await;
        assert_eq!(hit.kind, DeadlineKind::Idle);
    }
}
