//! Retrying a whole agent run, only when doing so cannot repeat a side
//! effect, and resuming a run whose tools already ran.
//!
//! Transport retries live in the client: they replay one request before any
//! byte of the response has arrived. This module sits one level up. A failed
//! *run* may already have streamed text to the user, executed a tool, written
//! a file or paid for a submission, and replaying it from the start would do
//! all of that again.
//!
//! The pieces, each usable on its own:
//!
//! - [`SideEffects`]: what a run's [`AgentEvent`]s say it already did. A pure
//!   function of the event log and the tool specs.
//! - [`RunRetry::decide`]: a pure decision from a [`RunFailure`], the attempt
//!   number, the side effects and a [`RunRetryPolicy`], producing a
//!   [`RetryDecision`]: `retry` from scratch, `resume` the transcript, or
//!   `stop` with one [`RetrySuppression`] reason.
//! - [`RunRetry::run`] (or [`AgentLoop::run_with_retry`]): a driver that runs,
//!   classifies a failure, decides, sleeps on the tokio clock and runs again.
//!
//! # The decision, in order
//!
//! The first rule that applies wins, so the reason is always the earliest
//! one:
//!
//! 1. `not_failed`: there is no failure.
//! 2. `cancel_requested`: the caller cancelled or an approver aborted.
//! 3. `missing_failure_signal`: the classifier found no evidence at all.
//! 4. `hard_quota`: the account is out of credit.
//! 5. `non_retryable_category`: the category is not one of rate limit,
//!    server, network, timeout or empty output, or its evidence is too weak:
//!    a rate limit must be a real 429 (not a text match on an error message),
//!    and a server or network failure must not carry a status below 500.
//! 6. `not_retryable`: the classifier said a retry could not succeed.
//! 7. The paid-request rule, when the policy is [`billable`] or a billable
//!    tool was submitted: `billable_network_rejection` for a network failure
//!    or timeout (the provider may already have charged), and
//!    `billable_status_not_retryable` for anything but a 429 or 503.
//! 8. `retry_after_too_long`: the provider asked for a longer wait than
//!    [`max_retry_after_ms`] (60 s by default).
//! 9. `unsafe_failure_stage`: a timeout or empty output that did not happen
//!    while waiting for the first token (or, when resuming, right after tool
//!    results).
//! 10. `attempt_limit_reached`: [`max_retries`] recoveries were already made
//!     (one by default; at most one for a paid request).
//! 11. *Resume*, when tools already ran and the failure came before the model
//!     produced anything after their results. The transcript is kept and the
//!     run continues with [`CONTINUATION_MESSAGE`].
//! 12. `user_visible_output_seen`: text or thinking reached the user.
//! 13. `tool_call_seen`: a tool executed. With
//!     [`replay_idempotent_tools`] on, only a call to a tool not marked
//!     [`idempotent`](crate::ToolSpec::idempotent) counts, whatever its
//!     outcome; a failed non-idempotent call therefore always blocks a retry.
//! 14. `artifact_write_seen`: a call that writes succeeded. Always blocks,
//!     even for idempotent tools.
//! 15. Otherwise *retry* from scratch.
//!
//! [`billable`]: RunRetryPolicy::billable
//! [`max_retry_after_ms`]: RunRetryPolicy::max_retry_after_ms
//! [`max_retries`]: RunRetryPolicy::max_retries
//! [`replay_idempotent_tools`]: RunRetryPolicy::replay_idempotent_tools
//!
//! # Delays
//!
//! A `Retry-After` from the provider is used as is. Otherwise the delay is
//! "equal jitter" over a doubling backoff: base 1 s for rate limits and 0.5 s
//! for everything else, doubling per attempt, capped at 8 s, and then a
//! uniformly random point in its upper half. The random value is an argument,
//! so the decision stays pure.
//!
//! ```
//! use cosmos_llm::CosmosError;
//! use cosmos_llm_tool::run_retry::{RetryDecision, RunRetry, RunRetryPolicy, SideEffects};
//! use cosmos_llm_tool::{classify_run, AgentEvent};
//!
//! let events = [AgentEvent::TurnStarted { turn: 1 }];
//! let err = CosmosError::Timeout {
//!     provider: "anthropic".into(),
//!     elapsed: std::time::Duration::from_secs(60),
//! };
//! let failure = classify_run(&events, Some(&err));
//! let effects = SideEffects::from_events(&events, &[]);
//!
//! let decision = RunRetry::decide(Some(&failure), 1, &effects, &RunRetryPolicy::default(), 0.0);
//! // Attempt 1, base 0.5 s, equal jitter at its floor.
//! assert_eq!(decision, RetryDecision::Retry { delay_ms: 250 });
//! ```

use std::collections::BTreeMap;
use std::sync::Mutex;
use std::time::Duration;

use cosmos_llm::failure::FailureCategory;
use cosmos_llm::{CosmosError, Message, Role};
use retry_policy::{Jitter, ProcessRandomness, Randomness, RetryPolicy};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::mpsc;

use crate::agent::{AgentLoop, Completer, RunHandles, RunOutcome};
use crate::events::{AgentEvent, ToolOutcome};
use crate::failure::{classify_run, EvidenceLevel, FailureMechanism, FailureStage, RunFailure};
use crate::spec::{ToolEffect, ToolSpec};

/// Version of the [`RetryDecision`] rules. Bump it when a rule changes.
pub const RUN_RETRY_VERSION: u32 = 1;

/// The user message appended when a run resumes after its tools ran.
pub const CONTINUATION_MESSAGE: &str = "The previous request failed with a transient error \
after some tool calls had already run. Treat every tool result already committed in this \
session as completed and do not repeat those tool calls. Continue from where you left off.";

/// The result given to a tool call that has no result when a run resumes.
pub const LOST_RESULT_TEXT: &str =
    "The run failed before this tool call's result was recorded. It may or may not have taken \
effect; check before repeating it.";

/// What a run already did that a replay would do again.
///
/// Derived from the run's [`AgentEvent`]s with [`SideEffects::from_events`],
/// counting every attempt in the log: a tool that ran in attempt 1 still ran.
///
/// # Examples
///
/// ```
/// use cosmos_llm_tool::run_retry::SideEffects;
/// use cosmos_llm_tool::AgentEvent;
///
/// let events = [
///     AgentEvent::TurnStarted { turn: 1 },
///     AgentEvent::TextDelta { text: "Looking".into() },
/// ];
/// let fx = SideEffects::from_events(&events, &[]);
/// assert_eq!(fx.visible_output, 1);
/// assert!(fx.tool_calls == 0 && fx.writes == 0);
/// ```
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(default)]
pub struct SideEffects {
    /// Non-empty text or thinking deltas the user may have seen.
    pub visible_output: u32,
    /// Tool calls that started executing (`ToolStarted`). Denied calls and
    /// calls to unknown tools never ran and are not counted.
    pub tool_calls: u32,
    /// Executed calls whose tool is not marked idempotent (or not known).
    pub non_idempotent_calls: u32,
    /// Successful calls whose effect is [`ToolEffect::Mutating`] or whose
    /// tool is marked destructive.
    pub writes: u32,
    /// Executed calls to a tool marked billable.
    pub billable_submits: u32,
}

/// The traits of one tool call that matter to [`SideEffects`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
#[non_exhaustive]
pub struct CallTraits {
    /// The call's effect.
    pub effect: ToolEffect,
    /// The tool is marked destructive.
    pub destructive: bool,
    /// The tool is safe to repeat.
    pub idempotent: bool,
    /// Each call is paid for.
    pub billable: bool,
}

impl CallTraits {
    /// The static traits of a spec.
    pub fn from_spec(spec: &ToolSpec) -> Self {
        Self {
            effect: spec.static_effect(),
            destructive: spec.hints.destructive,
            idempotent: spec.idempotent,
            billable: spec.billable,
        }
    }

    /// Whether a successful call writes something.
    pub fn writes(&self) -> bool {
        self.effect == ToolEffect::Mutating || self.destructive
    }
}

impl SideEffects {
    /// Counts the side effects in `events`, looking tools up in `specs` by
    /// name. A tool missing from `specs` counts as not idempotent, not
    /// billable, and not a write.
    pub fn from_events(events: &[AgentEvent], specs: &[ToolSpec]) -> Self {
        let by_name: BTreeMap<&str, CallTraits> = specs
            .iter()
            .map(|s| (s.name.as_str(), CallTraits::from_spec(s)))
            .collect();
        Self::from_events_with(events, |name, _| {
            by_name.get(name).copied().unwrap_or_default()
        })
    }

    /// As [`from_events`](Self::from_events), with the traits of each call
    /// computed from its tool name and arguments (so a shell tool can report
    /// `cat` as read-only).
    pub fn from_events_with(
        events: &[AgentEvent],
        traits: impl Fn(&str, &Value) -> CallTraits,
    ) -> Self {
        let mut calls: BTreeMap<&str, CallTraits> = BTreeMap::new();
        let mut started: BTreeMap<&str, bool> = BTreeMap::new();
        let mut fx = Self::default();
        for event in events {
            match event {
                AgentEvent::TextDelta { text } | AgentEvent::ThinkingDelta { text }
                    if !text.is_empty() =>
                {
                    fx.visible_output += 1;
                }
                AgentEvent::ToolCallReady {
                    call_id,
                    name,
                    input,
                    ..
                } => {
                    calls.insert(call_id.as_str(), traits(name, input));
                }
                // A foreign agent's call that is already running counts as
                // started; its traits are not known yet.
                AgentEvent::ToolStarted { call_id } | AgentEvent::ToolInFlight { call_id, .. } => {
                    let t = calls.get(call_id.as_str()).copied().unwrap_or_default();
                    started.insert(call_id.as_str(), true);
                    fx.tool_calls += 1;
                    if !t.idempotent {
                        fx.non_idempotent_calls += 1;
                    }
                    if t.billable {
                        fx.billable_submits += 1;
                    }
                }
                AgentEvent::ToolFinished { call_id, result } => {
                    let ran = started.get(call_id.as_str()).copied().unwrap_or(false);
                    let t = calls.get(call_id.as_str()).copied().unwrap_or_default();
                    if ran && !result.is_error && t.writes() {
                        fx.writes += 1;
                    }
                }
                _ => {}
            }
        }
        fx
    }
}

/// Why a failed run is not retried or resumed.
///
/// Listed in the order the rules are checked; see the
/// [module docs](self).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum RetrySuppression {
    /// The run did not fail.
    NotFailed,
    /// The caller cancelled, or an approver aborted.
    CancelRequested,
    /// Nothing says what went wrong.
    MissingFailureSignal,
    /// The account is out of credit or quota.
    HardQuota,
    /// The category (or its evidence) is not one a retry fixes.
    NonRetryableCategory,
    /// The classifier said a retry could not succeed.
    NotRetryable,
    /// A paid request failed at the network level; it may have been billed.
    BillableNetworkRejection,
    /// A paid request failed with something other than 429 or 503.
    BillableStatusNotRetryable,
    /// The provider asked for a wait longer than the policy allows.
    RetryAfterTooLong,
    /// A timeout or empty response at a stage where repeating is unsafe.
    UnsafeFailureStage,
    /// The policy's retry limit was reached.
    AttemptLimitReached,
    /// The user already saw output from the run.
    UserVisibleOutputSeen,
    /// A tool already ran.
    ToolCallSeen,
    /// A tool already wrote something.
    ArtifactWriteSeen,
}

/// What to do about a failed run.
///
/// On the wire, a `type`-tagged object with the delay in milliseconds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RetryDecision {
    /// Nothing happened that a replay would repeat: wait, restore the history
    /// to where the attempt started, and run again.
    Retry {
        /// How long to wait first.
        delay_ms: u64,
    },
    /// Tools already ran: wait, keep the transcript, close any call left
    /// without a result, append `message` and run again.
    Resume {
        /// How long to wait first.
        delay_ms: u64,
        /// The user message to append, [`CONTINUATION_MESSAGE`].
        message: String,
    },
    /// Give up; the error stands.
    Stop {
        /// The first rule that ruled out a recovery.
        reason: RetrySuppression,
    },
}

impl RetryDecision {
    /// The wait before the next attempt, if there is one.
    pub fn delay(&self) -> Option<Duration> {
        match self {
            Self::Retry { delay_ms } | Self::Resume { delay_ms, .. } => {
                Some(Duration::from_millis(*delay_ms))
            }
            Self::Stop { .. } => None,
        }
    }

    /// The suppression reason, for a `Stop`.
    pub fn stop_reason(&self) -> Option<RetrySuppression> {
        match self {
            Self::Stop { reason } => Some(*reason),
            _ => None,
        }
    }
}

/// The knobs of [`RunRetry`]. Plain data; loads from JSON or `.trongo`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(default)]
pub struct RunRetryPolicy {
    /// Recoveries (retries plus resumes) allowed per run. Default 1.
    pub max_retries: u32,
    /// Allow resuming after tool calls. Default on.
    pub resume: bool,
    /// Let a run whose executed calls were all to idempotent tools, and
    /// wrote nothing, be retried from scratch. Default off.
    pub replay_idempotent_tools: bool,
    /// Every model request of this run is a paid submission (a media or batch
    /// endpoint), so the paid-request rule applies. Default off.
    pub billable: bool,
    /// First backoff for rate limits. Default 1000.
    pub rate_limit_base_delay_ms: u64,
    /// First backoff for everything else. Default 500.
    pub base_delay_ms: u64,
    /// Cap on a computed backoff. Default 8000.
    pub max_delay_ms: u64,
    /// Longest `Retry-After` to obey; a longer one stops. Default 60000.
    pub max_retry_after_ms: u64,
}

impl Default for RunRetryPolicy {
    fn default() -> Self {
        Self {
            max_retries: 1,
            resume: true,
            replay_idempotent_tools: false,
            billable: false,
            rate_limit_base_delay_ms: 1_000,
            base_delay_ms: 500,
            max_delay_ms: 8_000,
            max_retry_after_ms: 60_000,
        }
    }
}

impl RunRetryPolicy {
    /// The default policy.
    pub fn new() -> Self {
        Self::default()
    }

    /// A policy that never retries.
    pub fn none() -> Self {
        Self {
            max_retries: 0,
            ..Self::default()
        }
    }

    /// Sets [`max_retries`](Self::max_retries).
    #[must_use]
    pub fn max_retries(mut self, n: u32) -> Self {
        self.max_retries = n;
        self
    }

    /// Sets [`resume`](Self::resume).
    #[must_use]
    pub fn resume(mut self, yes: bool) -> Self {
        self.resume = yes;
        self
    }

    /// Sets [`replay_idempotent_tools`](Self::replay_idempotent_tools).
    #[must_use]
    pub fn replay_idempotent_tools(mut self, yes: bool) -> Self {
        self.replay_idempotent_tools = yes;
        self
    }

    /// Sets [`billable`](Self::billable).
    #[must_use]
    pub fn billable(mut self, yes: bool) -> Self {
        self.billable = yes;
        self
    }

    /// The jittered backoff before the recovery after attempt `attempt`
    /// (counting from 1), given `random` in `[0, 1)`.
    pub fn backoff(&self, category: FailureCategory, attempt: u32, random: f64) -> Duration {
        let base = if category == FailureCategory::RateLimit {
            self.rate_limit_base_delay_ms
        } else {
            self.base_delay_ms
        };
        let curve = RetryPolicy::new()
            .initial_backoff(Duration::from_millis(base))
            .max_backoff(Duration::from_millis(self.max_delay_ms))
            .multiplier(2.0);
        Jitter::Equal.apply(curve.backoff_for(attempt), random)
    }
}

/// Run-level retry: the pure decision, and a driver around
/// [`AgentLoop::run_with`].
///
/// See the [module docs](self) for the rules.
pub struct RunRetry {
    policy: RunRetryPolicy,
    rng: Mutex<Box<dyn Randomness + Send>>,
}

impl std::fmt::Debug for RunRetry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RunRetry")
            .field("policy", &self.policy)
            .finish_non_exhaustive()
    }
}

impl Default for RunRetry {
    fn default() -> Self {
        Self::new(RunRetryPolicy::default())
    }
}

fn is_real_429(failure: &RunFailure) -> bool {
    failure.evidence.error_variant.as_deref() == Some("rate_limit")
        || failure.evidence.http_status == Some(429)
}

fn is_503(failure: &RunFailure) -> bool {
    failure.evidence.http_status == Some(503)
}

/// Whether the category is one a retry fixes, with strong enough evidence.
fn category_allows(failure: &RunFailure) -> bool {
    use FailureCategory as C;
    match failure.category {
        C::RateLimit => is_real_429(failure),
        // Disconnects, overload, routing and 5xx. A status below 500 means
        // the provider answered and refused, whatever the text matched.
        C::Server | C::Network => !failure.evidence.http_status.is_some_and(|s| s < 500),
        C::Timeout | C::EmptyOutput => true,
        _ => false,
    }
}

/// Whether the transcript can be continued instead of replayed.
fn resumable(failure: &RunFailure, fx: &SideEffects, policy: &RunRetryPolicy) -> bool {
    policy.resume
        && fx.tool_calls > 0
        && matches!(
            failure.stage,
            FailureStage::PostToolResume
                | FailureStage::ToolOutstanding
                | FailureStage::FirstTokenWait
        )
}

impl RunRetry {
    /// A driver with `policy` and a process-seeded random source.
    pub fn new(policy: RunRetryPolicy) -> Self {
        Self {
            policy,
            rng: Mutex::new(Box::new(ProcessRandomness::new())),
        }
    }

    /// Replaces the random source used for jitter, for deterministic tests.
    #[must_use]
    pub fn with_randomness(self, rng: impl Randomness + Send + 'static) -> Self {
        Self {
            rng: Mutex::new(Box::new(rng)),
            ..self
        }
    }

    /// The policy.
    pub fn policy(&self) -> &RunRetryPolicy {
        &self.policy
    }

    /// Decides what to do after attempt `attempt` (counting from 1) failed
    /// with `failure`, given what the run already did. `random` in `[0, 1)`
    /// picks the jitter.
    ///
    /// Pure: same input, same decision. `None` for `failure` means the run
    /// did not fail.
    pub fn decide(
        failure: Option<&RunFailure>,
        attempt: u32,
        side_effects: &SideEffects,
        policy: &RunRetryPolicy,
        random: f64,
    ) -> RetryDecision {
        use RetrySuppression as R;
        let stop = |reason| RetryDecision::Stop { reason };

        let Some(failure) = failure else {
            return stop(R::NotFailed);
        };
        if matches!(
            failure.category,
            FailureCategory::Cancelled | FailureCategory::Aborted
        ) {
            return stop(R::CancelRequested);
        }
        if failure.evidence_level == EvidenceLevel::None {
            return stop(R::MissingFailureSignal);
        }
        if failure.category == FailureCategory::InsufficientQuota {
            return stop(R::HardQuota);
        }
        if !category_allows(failure) {
            return stop(R::NonRetryableCategory);
        }
        if !failure.retryable {
            return stop(R::NotRetryable);
        }

        let paid = policy.billable || side_effects.billable_submits > 0;
        if paid {
            if matches!(
                failure.category,
                FailureCategory::Network | FailureCategory::Timeout
            ) || failure.mechanism == FailureMechanism::TransportFailure
            {
                return stop(R::BillableNetworkRejection);
            }
            if !(is_real_429(failure) || is_503(failure)) {
                return stop(R::BillableStatusNotRetryable);
            }
        }

        let retry_after = failure.evidence.retry_after_ms;
        if retry_after.is_some_and(|ms| ms > policy.max_retry_after_ms) {
            return stop(R::RetryAfterTooLong);
        }

        let resume = resumable(failure, side_effects, policy);
        if matches!(
            failure.category,
            FailureCategory::Timeout | FailureCategory::EmptyOutput
        ) {
            let safe = failure.stage == FailureStage::FirstTokenWait
                || (resume && failure.stage == FailureStage::PostToolResume);
            if !safe {
                return stop(R::UnsafeFailureStage);
            }
        }

        let limit = if paid {
            policy.max_retries.min(1)
        } else {
            policy.max_retries
        };
        if attempt > limit {
            return stop(R::AttemptLimitReached);
        }

        let delay_ms = retry_after.unwrap_or_else(|| {
            let d = policy.backoff(failure.category, attempt, random);
            u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
        });

        if resume {
            return RetryDecision::Resume {
                delay_ms,
                message: CONTINUATION_MESSAGE.to_owned(),
            };
        }
        if side_effects.visible_output > 0 {
            return stop(R::UserVisibleOutputSeen);
        }
        let unrepeatable = if policy.replay_idempotent_tools {
            side_effects.non_idempotent_calls
        } else {
            side_effects.tool_calls
        };
        if unrepeatable > 0 {
            return stop(R::ToolCallSeen);
        }
        if side_effects.writes > 0 {
            return stop(R::ArtifactWriteSeen);
        }
        RetryDecision::Retry { delay_ms }
    }

    fn random(&self) -> f64 {
        match self.rng.lock() {
            Ok(mut rng) => rng.next_f64(),
            Err(poisoned) => poisoned.into_inner().next_f64(),
        }
    }

    /// Runs `agent` on `history`, recovering from failures the policy
    /// allows.
    ///
    /// Each failed attempt is classified with [`classify_run`] over every
    /// event seen so far, decided with [`decide`](Self::decide), and
    /// announced as [`AgentEvent::RetryDecided`] (also for the final `stop`).
    /// A `retry` truncates `history` to where the attempt started; a `resume`
    /// closes dangling tool calls and appends the continuation message. The
    /// wait uses `tokio::time`, so a test with paused time runs instantly,
    /// and cancelling `handles.cancel` during it ends the run with the
    /// original error.
    ///
    /// # Errors
    ///
    /// The last attempt's error, when the policy gives up.
    pub async fn run(
        &self,
        agent: &AgentLoop,
        client: &dyn Completer,
        history: &mut Vec<Message>,
        handles: &RunHandles,
    ) -> Result<RunOutcome, CosmosError> {
        let outer = handles.events.clone().or_else(|| agent.default_events());
        let specs = agent.registry_ref();
        let mut log: Vec<AgentEvent> = Vec::new();
        let mut attempt: u32 = 0;

        loop {
            attempt += 1;
            let start = history.len();
            let (tx, mut rx) = mpsc::channel::<AgentEvent>(256);
            let attempt_handles = RunHandles {
                events: Some(tx),
                ..handles.clone()
            };
            let run = {
                let history = &mut *history;
                async move {
                    let h = attempt_handles;
                    agent.run_with(client, history, &h).await
                }
            };
            let forward = async {
                while let Some(event) = rx.recv().await {
                    if let Some(out) = &outer {
                        let _ = out.send(event.clone()).await;
                    }
                    log.push(event);
                }
            };
            let (result, ()) = tokio::join!(run, forward);

            let err = match result {
                Ok(outcome) => return Ok(outcome),
                Err(err) => err,
            };

            let failure = classify_run(&log, Some(&err));
            let effects =
                SideEffects::from_events_with(&log, |name, input| match specs.get(name) {
                    Some(tool) => CallTraits {
                        effect: tool.call_effect(input),
                        destructive: tool.call_hints(input).destructive,
                        idempotent: tool.idempotent,
                        billable: tool.billable,
                    },
                    None => CallTraits::default(),
                });
            let decision = if handles.cancel.is_cancelled() {
                RetryDecision::Stop {
                    reason: RetrySuppression::CancelRequested,
                }
            } else {
                Self::decide(
                    Some(&failure),
                    attempt,
                    &effects,
                    &self.policy,
                    self.random(),
                )
            };

            let event = AgentEvent::RetryDecided {
                attempt,
                decision: decision.clone(),
            };
            if let Some(out) = &outer {
                let _ = out.send(event.clone()).await;
            }
            log.push(event);

            let Some(delay) = decision.delay() else {
                return Err(err);
            };
            tokio::select! {
                () = tokio::time::sleep(delay) => {}
                () = handles.cancel.cancelled() => return Err(err),
            }

            match decision {
                RetryDecision::Retry { .. } => history.truncate(start),
                RetryDecision::Resume { message, .. } => resume_history(history, &message),
                RetryDecision::Stop { .. } => unreachable!("stop has no delay"),
            }
        }
    }
}

/// Gives every tool call in the last assistant message that has no result a
/// synthetic error result, so the history is valid for every provider.
/// Returns how many were closed.
///
/// The same rule an interrupt follows: a call never left without a result.
///
/// # Examples
///
/// ```
/// use cosmos_llm::{ContentBlock, Message};
/// use cosmos_llm_tool::run_retry::close_dangling_tool_calls;
/// use cosmos_llm_tool::validate_history;
/// use serde_json::json;
///
/// let mut history = vec![
///     Message::user("go"),
///     Message::assistant_blocks(vec![ContentBlock::ToolUse {
///         id: "c1".into(),
///         name: "edit".into(),
///         input: json!({}),
///     }]),
/// ];
/// assert!(validate_history(&history).is_err());
/// assert_eq!(close_dangling_tool_calls(&mut history), 1);
/// assert!(validate_history(&history).is_ok());
/// ```
pub fn close_dangling_tool_calls(history: &mut Vec<Message>) -> usize {
    let Some(at) = history.iter().rposition(|m| m.role == Role::Assistant) else {
        return 0;
    };
    let answered: Vec<String> = history[at + 1..]
        .iter()
        .flat_map(|m| m.content.iter())
        .filter_map(|b| match b {
            cosmos_llm::ContentBlock::ToolResult { tool_use_id, .. } => Some(tool_use_id.clone()),
            _ => None,
        })
        .collect();
    let open: Vec<String> = history[at]
        .tool_calls()
        .map(|c| c.id)
        .filter(|id| !answered.contains(id))
        .collect();
    if open.is_empty() {
        return 0;
    }
    // Results must directly follow the call; anything after the assistant
    // message that is not a result (a note, steered input) moves after them.
    let tail: Vec<Message> = history.drain(at + 1..).collect();
    let (results, rest): (Vec<Message>, Vec<Message>) =
        tail.into_iter().partition(Message::is_tool_result);
    history.extend(results);
    let lost = ToolOutcome::error(LOST_RESULT_TEXT);
    for id in &open {
        history.push(Message::tool_result_blocks(
            id.clone(),
            lost.content.clone(),
            true,
        ));
    }
    history.extend(rest);
    open.len()
}

/// Prepares `history` for a resumed run: closes dangling tool calls and adds
/// `message` as a user turn, unless the last user turn already says it.
pub fn resume_history(history: &mut Vec<Message>, message: &str) {
    close_dangling_tool_calls(history);
    let repeated = history
        .last()
        .is_some_and(|m| m.role == Role::User && !m.is_tool_result() && m.text() == message);
    if !repeated {
        history.push(Message::user(message));
    }
}

impl AgentLoop {
    /// [`run_with`](AgentLoop::run_with), recovering from failures `retry`
    /// allows. See [`RunRetry::run`].
    ///
    /// # Errors
    ///
    /// The last attempt's error, when the policy gives up.
    pub async fn run_with_retry(
        &self,
        client: &dyn Completer,
        history: &mut Vec<Message>,
        handles: &RunHandles,
        retry: &RunRetry,
    ) -> Result<RunOutcome, CosmosError> {
        retry.run(self, client, history, handles).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::failure::FailureEvidence;
    use serde_json::json;

    fn timeout() -> CosmosError {
        CosmosError::Timeout {
            provider: "anthropic".into(),
            elapsed: Duration::from_secs(60),
        }
    }

    fn rate_limit(after: Option<Duration>) -> CosmosError {
        CosmosError::RateLimit {
            provider: "openai".into(),
            message: "slow down".into(),
            retry_after: after,
        }
    }

    fn server(status: u16) -> CosmosError {
        CosmosError::Server {
            provider: "openai".into(),
            status,
            message: "unavailable".into(),
        }
    }

    fn decide(events: &[AgentEvent], err: &CosmosError, attempt: u32) -> RetryDecision {
        decide_with(events, err, attempt, &RunRetryPolicy::default(), &[])
    }

    fn decide_with(
        events: &[AgentEvent],
        err: &CosmosError,
        attempt: u32,
        policy: &RunRetryPolicy,
        specs: &[ToolSpec],
    ) -> RetryDecision {
        let failure = classify_run(events, Some(err));
        let fx = SideEffects::from_events(events, specs);
        RunRetry::decide(Some(&failure), attempt, &fx, policy, 0.0)
    }

    /// A connection failure, as `classify_run` reports a `CosmosError::Network`
    /// (which needs a real `reqwest::Error` to build).
    fn network_failure(events: &[AgentEvent]) -> RunFailure {
        let mut f = classify_run(events, Some(&server(503)));
        f.category = FailureCategory::Network;
        f.mechanism = FailureMechanism::TransportFailure;
        f.code = "cosmos.network".into();
        f.evidence.error_variant = Some("network".into());
        f.evidence.http_status = None;
        f
    }

    fn stop(reason: RetrySuppression) -> RetryDecision {
        RetryDecision::Stop { reason }
    }

    fn ready(id: &str, name: &str) -> AgentEvent {
        AgentEvent::ToolCallReady {
            call_id: id.into(),
            name: name.into(),
            input: json!({}),
            origin: crate::ToolOrigin::Native,
        }
    }

    fn ran(id: &str, name: &str, ok: bool) -> Vec<AgentEvent> {
        vec![
            ready(id, name),
            AgentEvent::ToolStarted { call_id: id.into() },
            AgentEvent::ToolFinished {
                call_id: id.into(),
                result: if ok {
                    ToolOutcome::text("ok")
                } else {
                    ToolOutcome::error("boom")
                },
            },
        ]
    }

    fn tool_turn(calls: Vec<AgentEvent>) -> Vec<AgentEvent> {
        let mut events = vec![AgentEvent::TurnStarted { turn: 1 }];
        events.extend(calls);
        events.push(AgentEvent::TurnFinished {
            turn: 1,
            stop: crate::TurnStop::ToolUse,
        });
        events.push(AgentEvent::TurnStarted { turn: 2 });
        events
    }

    #[test]
    fn a_timeout_before_the_first_token_retries() {
        let events = [AgentEvent::TurnStarted { turn: 1 }];
        assert_eq!(
            decide(&events, &timeout(), 1),
            RetryDecision::Retry { delay_ms: 250 }
        );
    }

    #[test]
    fn visible_output_stops_a_retry() {
        let events = [
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::TextDelta {
                text: "Sure".into(),
            },
        ];
        // A timeout mid-stream is an unsafe stage; a server error is not, so
        // it reaches the visible-output rule.
        assert_eq!(
            decide(&events, &timeout(), 1),
            stop(RetrySuppression::UnsafeFailureStage)
        );
        assert_eq!(
            decide(&events, &server(503), 1),
            stop(RetrySuppression::UserVisibleOutputSeen)
        );
    }

    #[test]
    fn a_transient_error_after_a_tool_result_resumes() {
        let events = tool_turn(ran("c1", "edit", true));
        let d = decide(&events, &server(503), 1);
        assert_eq!(
            d,
            RetryDecision::Resume {
                delay_ms: 250,
                message: CONTINUATION_MESSAGE.into()
            }
        );
        // So does a timeout waiting for the reply to the tool results.
        assert!(matches!(
            decide(&events, &timeout(), 1),
            RetryDecision::Resume { .. }
        ));
    }

    #[test]
    fn resume_off_falls_back_to_the_tool_call_rule() {
        let events = tool_turn(ran("c1", "read", true));
        let policy = RunRetryPolicy::default().resume(false);
        assert_eq!(
            decide_with(&events, &server(503), 1, &policy, &[]),
            stop(RetrySuppression::ToolCallSeen)
        );
    }

    #[test]
    fn idempotent_tools_may_be_replayed_when_asked() {
        let read = ToolSpec {
            idempotent: true,
            ..ToolSpec::new("read")
        };
        let events = tool_turn(ran("c1", "read", true));
        let policy = RunRetryPolicy::default()
            .resume(false)
            .replay_idempotent_tools(true);
        assert!(matches!(
            decide_with(
                &events,
                &server(503),
                1,
                &policy,
                std::slice::from_ref(&read)
            ),
            RetryDecision::Retry { .. }
        ));

        // A failed non-idempotent call blocks the retry, but not a resume.
        let mut events = tool_turn(ran("c1", "read", true));
        events.splice(1..1, ran("c2", "post", false));
        assert_eq!(
            decide_with(
                &events,
                &server(503),
                1,
                &policy,
                std::slice::from_ref(&read)
            ),
            stop(RetrySuppression::ToolCallSeen)
        );
        assert!(matches!(
            decide_with(
                &events,
                &server(503),
                1,
                &policy.clone().resume(true),
                &[read]
            ),
            RetryDecision::Resume { .. }
        ));
    }

    #[test]
    fn an_idempotent_write_still_blocks_a_replay() {
        let write = ToolSpec {
            idempotent: true,
            effect: Some(ToolEffect::Mutating),
            ..ToolSpec::new("write")
        };
        let events = tool_turn(ran("c1", "write", true));
        let policy = RunRetryPolicy::default()
            .resume(false)
            .replay_idempotent_tools(true);
        assert_eq!(
            decide_with(&events, &server(503), 1, &policy, &[write]),
            stop(RetrySuppression::ArtifactWriteSeen)
        );
    }

    #[test]
    fn the_default_limit_is_one_recovery() {
        let events = [AgentEvent::TurnStarted { turn: 1 }];
        assert_eq!(
            decide(&events, &timeout(), 2),
            stop(RetrySuppression::AttemptLimitReached)
        );
        let policy = RunRetryPolicy::default().max_retries(3);
        assert!(matches!(
            decide_with(&events, &timeout(), 3, &policy, &[]),
            RetryDecision::Retry { .. }
        ));
    }

    #[test]
    fn rules_apply_in_order() {
        let events = [AgentEvent::TurnStarted { turn: 1 }];
        let policy = RunRetryPolicy::default();
        let fx = SideEffects::default();
        assert_eq!(
            RunRetry::decide(None, 1, &fx, &policy, 0.0),
            stop(RetrySuppression::NotFailed)
        );
        assert_eq!(
            decide(&events, &CosmosError::Cancelled, 1),
            stop(RetrySuppression::CancelRequested)
        );
        let quota = CosmosError::InsufficientQuota {
            provider: "openai".into(),
            message: "add credits".into(),
        };
        assert_eq!(
            decide(&events, &quota, 1),
            stop(RetrySuppression::HardQuota)
        );
        let auth = CosmosError::Authentication {
            provider: "openai".into(),
            message: "bad key".into(),
        };
        assert_eq!(
            decide(&events, &auth, 1),
            stop(RetrySuppression::NonRetryableCategory)
        );
        // A server error that is really a refusal.
        assert_eq!(
            decide(&events, &server(400), 1),
            stop(RetrySuppression::NonRetryableCategory)
        );
        // A protocol error is deterministic.
        let protocol = CosmosError::streaming("anthropic", "bad frame");
        assert_eq!(
            decide(&events, &protocol, 1),
            stop(RetrySuppression::NonRetryableCategory)
        );

        // No evidence at all.
        let blank = classify_run(&[AgentEvent::TurnStarted { turn: 1 }], None);
        assert_eq!(blank.evidence_level, EvidenceLevel::None);
        assert_eq!(
            RunRetry::decide(Some(&blank), 1, &fx, &policy, 0.0),
            stop(RetrySuppression::MissingFailureSignal)
        );
    }

    #[test]
    fn a_rate_limit_needs_a_real_429() {
        let events = [AgentEvent::TurnStarted { turn: 1 }];
        assert_eq!(
            decide(&events, &rate_limit(None), 1),
            RetryDecision::Retry { delay_ms: 500 }
        );
        // The same category from a text match on a generic error.
        let mut failure = classify_run(&events, Some(&rate_limit(None)));
        failure.evidence = FailureEvidence {
            error_variant: Some("api".into()),
            ..failure.evidence
        };
        failure.evidence_level = EvidenceLevel::TextPattern;
        assert_eq!(
            RunRetry::decide(
                Some(&failure),
                1,
                &SideEffects::default(),
                &RunRetryPolicy::default(),
                0.0
            ),
            stop(RetrySuppression::NonRetryableCategory)
        );
    }

    #[test]
    fn retry_after_is_obeyed_up_to_the_cap() {
        let events = [AgentEvent::TurnStarted { turn: 1 }];
        assert_eq!(
            decide(&events, &rate_limit(Some(Duration::from_secs(20))), 1),
            RetryDecision::Retry { delay_ms: 20_000 }
        );
        assert_eq!(
            decide(&events, &rate_limit(Some(Duration::from_secs(61))), 1),
            stop(RetrySuppression::RetryAfterTooLong)
        );
    }

    #[test]
    fn backoff_is_equal_jitter_doubling_to_eight_seconds() {
        let p = RunRetryPolicy::default();
        let ms = |c, a, r| p.backoff(c, a, r).as_millis();
        assert_eq!(ms(FailureCategory::RateLimit, 1, 0.0), 500);
        assert_eq!(ms(FailureCategory::RateLimit, 1, 1.0), 1_000);
        assert_eq!(ms(FailureCategory::RateLimit, 2, 1.0), 2_000);
        assert_eq!(ms(FailureCategory::Server, 1, 1.0), 500);
        assert_eq!(ms(FailureCategory::Server, 3, 0.5), 1_500);
        assert_eq!(ms(FailureCategory::Server, 10, 1.0), 8_000);
        assert_eq!(ms(FailureCategory::Server, 10, 0.0), 4_000);
    }

    #[test]
    fn billable_requests_follow_the_paid_rule() {
        let events = [AgentEvent::TurnStarted { turn: 1 }];
        let paid = RunRetryPolicy::default().billable(true).max_retries(3);
        let network = network_failure(&events);
        let fx = SideEffects::default();
        assert!(matches!(
            RunRetry::decide(Some(&network), 1, &fx, &RunRetryPolicy::default(), 0.0),
            RetryDecision::Retry { .. }
        ));
        assert_eq!(
            RunRetry::decide(Some(&network), 1, &fx, &paid, 0.0),
            stop(RetrySuppression::BillableNetworkRejection)
        );
        assert_eq!(
            decide_with(&events, &timeout(), 1, &paid, &[]),
            stop(RetrySuppression::BillableNetworkRejection)
        );
        assert_eq!(
            decide_with(&events, &server(500), 1, &paid, &[]),
            stop(RetrySuppression::BillableStatusNotRetryable)
        );
        assert!(matches!(
            decide_with(&events, &server(503), 1, &paid, &[]),
            RetryDecision::Retry { .. }
        ));
        assert_eq!(
            decide_with(
                &events,
                &rate_limit(Some(Duration::from_secs(30))),
                1,
                &paid,
                &[]
            ),
            RetryDecision::Retry { delay_ms: 30_000 }
        );
        assert_eq!(
            decide_with(
                &events,
                &rate_limit(Some(Duration::from_secs(90))),
                1,
                &paid,
                &[]
            ),
            stop(RetrySuppression::RetryAfterTooLong)
        );
        // Once only, whatever the policy says.
        assert_eq!(
            decide_with(&events, &server(503), 2, &paid, &[]),
            stop(RetrySuppression::AttemptLimitReached)
        );
    }

    #[test]
    fn a_billable_tool_submit_switches_on_the_paid_rule() {
        let image = ToolSpec {
            billable: true,
            ..ToolSpec::new("image")
        };
        let events = tool_turn(ran("c1", "image", true));
        let fx = SideEffects::from_events(&events, std::slice::from_ref(&image));
        assert_eq!(fx.billable_submits, 1);
        assert_eq!(
            decide_with(&events, &timeout(), 1, &RunRetryPolicy::default(), &[image]),
            stop(RetrySuppression::BillableNetworkRejection)
        );
    }

    #[test]
    fn side_effects_count_what_ran() {
        let write = ToolSpec {
            effect: Some(ToolEffect::Mutating),
            ..ToolSpec::new("write")
        };
        let mut events = vec![
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::TextDelta { text: "".into() },
            AgentEvent::ThinkingDelta { text: "hm".into() },
            // Denied: never started.
            ready("d", "write"),
            AgentEvent::ToolFinished {
                call_id: "d".into(),
                result: ToolOutcome::error("denied"),
            },
        ];
        events.extend(ran("w1", "write", true));
        events.extend(ran("w2", "write", false));
        events.extend(ran("u", "unknown", true));
        let fx = SideEffects::from_events(&events, &[write]);
        assert_eq!(
            fx,
            SideEffects {
                visible_output: 1,
                tool_calls: 3,
                non_idempotent_calls: 3,
                writes: 1,
                billable_submits: 0,
            }
        );
    }

    #[test]
    fn close_dangling_moves_trailing_notes_after_the_results() {
        use cosmos_llm::ContentBlock;
        let mut history = vec![
            Message::user("go"),
            Message::assistant_blocks(vec![
                ContentBlock::ToolUse {
                    id: "a".into(),
                    name: "t".into(),
                    input: json!({}),
                },
                ContentBlock::ToolUse {
                    id: "b".into(),
                    name: "t".into(),
                    input: json!({}),
                },
            ]),
            Message::tool_result("a", "done"),
            Message::user("note"),
        ];
        assert_eq!(close_dangling_tool_calls(&mut history), 1);
        crate::validate_history(&history).unwrap();
        assert_eq!(history.last().unwrap().text(), "note");
        assert_eq!(close_dangling_tool_calls(&mut history), 0);
    }

    #[test]
    fn resume_history_does_not_repeat_the_message() {
        let mut history = vec![Message::user("go")];
        resume_history(&mut history, CONTINUATION_MESSAGE);
        resume_history(&mut history, CONTINUATION_MESSAGE);
        assert_eq!(history.len(), 2);
    }
}
