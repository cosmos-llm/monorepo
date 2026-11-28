//! One verdict per failed run: what failed, at which stage, who can fix it,
//! and whether trying again is safe to consider.
//!
//! [`classify_run`] is a pure function over the loop's [`AgentEvent`] stream
//! and the error `run` returned. It produces a [`RunFailure`], a data-only IR
//! that a retry policy, a session log or a UI can consume without knowing how
//! it was derived.
//!
//! # Evidence, strongest first
//!
//! 1. **The error value.** A specific [`CosmosError`] variant (from a status
//!    code or a provider error type) decides the category outright
//!    (`structured_code`, or `protocol_error` for unreadable responses). A
//!    generic one (`Api`, `InvalidRequest`, ...) may be refined by the
//!    provider error pattern table ([`cosmos_llm::failure`]), and the verdict
//!    then says `text_pattern` and names the rule.
//! 2. **The last [`AgentEvent::Error`] of the final attempt**, when there is
//!    no error value: its message goes through the same table.
//! 3. **A failed output contract**: the final attempt's
//!    [`AgentEvent::RunVerdict`] says the declared output is missing,
//!    untouched, unreadable or the wrong type. Category `output_contract`,
//!    code `contract.<status>`, domain `client_product`.
//! 4. **Lifecycle signals**: how the final turn ended (interrupted, aborted,
//!    step cap, no output at all), or that it never ended.
//! 5. **Nothing**: `unknown`, with code `agent.terminated_unknown`.
//!
//! Whatever is used is recorded in [`RunFailure::evidence`], and there is
//! always a [`RunFailure::code`].
//!
//! # Attempts
//!
//! An *attempt* is one call to `AgentLoop::run` (or a resumed run). Within a
//! run `TurnStarted.turn` counts up from 1, so an attempt starts at a
//! `TurnStarted` whose `turn` is 1 or does not exceed the previous one. A
//! caller that retries a run and keeps one event log therefore gets one
//! attempt per run. Only the final attempt is read, so a timeout from attempt
//! 1 cannot leak into the verdict on attempt 2. Within that attempt, the
//! events from the last `TurnStarted` on are the *final turn*.
//!
//! # Stage
//!
//! In order:
//!
//! - `tool_outstanding`: a call reached `ToolCallReady` and has no
//!   `ToolFinished`.
//! - `post_tool_resume`: the attempt's latest progress was a tool result. The
//!   model had results to continue from and produced nothing after them.
//! - `first_token_wait`: the final turn produced no model output (text,
//!   thinking, or a tool call).
//! - `mid_stream`: otherwise.
//!
//! ```
//! use cosmos_llm::failure::FailureCategory;
//! use cosmos_llm::CosmosError;
//! use cosmos_llm_tool::failure::{classify_run, FailureStage};
//! use cosmos_llm_tool::AgentEvent;
//!
//! let events = [AgentEvent::TurnStarted { turn: 1 }];
//! let err = CosmosError::Authentication {
//!     provider: "openai".into(),
//!     message: "invalid api key".into(),
//! };
//! let verdict = classify_run(&events, Some(&err));
//! assert_eq!(verdict.category, FailureCategory::Authentication);
//! assert_eq!(verdict.stage, FailureStage::FirstTokenWait);
//! assert!(!verdict.retryable);
//! ```

use std::collections::BTreeSet;

use cosmos_llm::failure::{classify_error, classify_text, ErrorPatternTable, FailureCategory};
use cosmos_llm::CosmosError;
use serde::{Deserialize, Serialize};

use crate::completion::DeliverableCheck;
use crate::events::{AgentEvent, TurnStop};

/// Version of the [`RunFailure`] envelope.
pub const RUN_FAILURE_VERSION: u32 = 1;

/// Version of the classification logic in this module. Bump it when a rule
/// here changes; the pattern table has its own version.
pub const CLASSIFIER_LOGIC_VERSION: u32 = 1;

/// `"{logic}.{table}"`: changes whenever this module's rules or the pattern
/// table change, so stored verdicts can be compared.
pub fn classifier_version() -> String {
    format!(
        "{CLASSIFIER_LOGIC_VERSION}.{}",
        ErrorPatternTable::builtin().version
    )
}

/// Where in the run the failure happened.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum FailureStage {
    /// The final turn had produced no model output.
    FirstTokenWait,
    /// The model was producing output.
    MidStream,
    /// A tool call was issued and had no result.
    ToolOutstanding,
    /// Tool results were in, and nothing came after them.
    PostToolResume,
}

/// How the failure happened.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum FailureMechanism {
    /// The provider refused the request (auth, quota, bad input, ...).
    ProviderRejection,
    /// A safety or policy system refused it.
    PolicyRejection,
    /// The account is throttled.
    RateLimited,
    /// The provider is overloaded or failing.
    ProviderUnavailable,
    /// The connection failed.
    TransportFailure,
    /// No first token arrived in time.
    FirstTokenTimeout,
    /// The stream went quiet after output had started.
    StreamIdleTimeout,
    /// No response to the request carrying tool results.
    PostToolResumeTimeout,
    /// A tool did not finish in time.
    ToolTimeout,
    /// The model returned nothing.
    EmptyResponse,
    /// A tool failed.
    ToolFailure,
    /// The response could not be read.
    ProtocolError,
    /// Local configuration is wrong.
    Misconfiguration,
    /// The caller cancelled.
    Cancelled,
    /// An approver aborted.
    UserAbort,
    /// A step cap or budget stopped the run.
    LimitReached,
    /// The run finished without producing its declared output.
    DeliverableMissing,
    /// Unknown.
    Unknown,
}

/// Which side of the system the failure belongs to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum FailureDomain {
    /// A policy or safety gate refused admission.
    PolicyAdmission,
    /// The provider's accounts, limits or capacity.
    ProviderControlPlane,
    /// Between client and provider: the network, the stream, the size of
    /// what was sent.
    CrossBoundary,
    /// The local setup: keys, configuration.
    ClientEnvironment,
    /// This program: its requests, its tools, its limits.
    ClientProduct,
}

/// How much to trust the verdict.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum EvidenceLevel {
    /// A specific error variant from a status code or provider error type.
    StructuredCode,
    /// The response or stream could not be read.
    ProtocolError,
    /// A pattern-table match on error text.
    TextPattern,
    /// The shape of the event stream alone.
    LifecycleSignal,
    /// Nothing.
    None,
}

/// Who can fix it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum RepairOwner {
    /// The person running the program: credentials, billing, model choice.
    User,
    /// Whoever built the request or the program.
    Integrator,
    /// The provider.
    Provider,
    /// The tool that failed.
    Tool,
    /// Nobody needs to: waiting or retrying is the fix.
    Nobody,
}

/// The one thing to suggest.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum UserAction {
    /// Try again.
    Retry,
    /// Wait, then try again.
    WaitAndRetry,
    /// Shorten the conversation or compact it.
    ReduceContext,
    /// Check the API key or login.
    CheckCredentials,
    /// Add credits or raise the plan.
    AddCredits,
    /// Pick a different model.
    ChooseAnotherModel,
    /// Change the request.
    FixRequest,
    /// Rephrase the prompt.
    Rephrase,
    /// Check the network connection.
    CheckNetwork,
    /// Fix the configuration.
    FixConfiguration,
    /// Raise the step cap or budget.
    RaiseLimit,
    /// Look at the failing tool.
    FixTool,
    /// Report a bug.
    ReportBug,
    /// Nothing to do.
    None,
}

/// Where the text a pattern matched came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum TextSource {
    /// The error value's message.
    Error,
    /// The final attempt's last `AgentEvent::Error`.
    ErrorEvent,
}

/// What the verdict was based on.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct FailureEvidence {
    /// Which attempt was classified, counting from 1.
    pub attempt: u32,
    /// Index into the events where that attempt starts.
    pub attempt_start: usize,
    /// The final turn's number, when the attempt has a `TurnStarted`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn: Option<u32>,
    /// The error value's variant (`"rate_limit"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_variant: Option<String>,
    /// The HTTP status, when the error carries one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub http_status: Option<u16>,
    /// The delay the provider asked for (`Retry-After`), in milliseconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_ms: Option<u64>,
    /// The pattern rule that matched.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pattern_rule: Option<String>,
    /// Where the matched text came from.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text_source: Option<TextSource>,
    /// How the final turn ended, when it did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_stop: Option<TurnStop>,
}

/// The verdict on one failed run.
///
/// `category` uses the same names as `CosmosError` variants; the other
/// dimensions are labels a policy can match on. `retryable` says a retry
/// could plausibly succeed, not that it is safe: whether a tool call or
/// visible output rules a retry out is the retry policy's decision, made from
/// `stage` and the run's side effects.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RunFailure {
    /// Envelope version, [`RUN_FAILURE_VERSION`].
    pub v: u32,
    /// What kind of failure.
    pub category: FailureCategory,
    /// A stable code, always present: `cosmos.<variant>[.<status>]`,
    /// `pattern.<rule>`, `stop.<turn stop>`, `lifecycle.<signal>`,
    /// `agent.error`, or `agent.terminated_unknown`.
    pub code: String,
    /// Human-readable detail, usually the error message.
    pub detail: String,
    /// Where in the run it failed.
    pub stage: FailureStage,
    /// How it failed.
    pub mechanism: FailureMechanism,
    /// Which side of the system it belongs to.
    pub domain: FailureDomain,
    /// How much to trust the verdict.
    pub evidence_level: EvidenceLevel,
    /// What the verdict was based on.
    pub evidence: FailureEvidence,
    /// Who can fix it.
    pub repair_owner: RepairOwner,
    /// Whether trying again could succeed.
    pub retryable: bool,
    /// What to suggest.
    pub user_action: UserAction,
    /// [`classifier_version`] at the time of classification.
    pub classifier_version: String,
}

/// The fixed labels of a category.
struct Profile {
    mechanism: FailureMechanism,
    domain: FailureDomain,
    owner: RepairOwner,
    action: UserAction,
    retryable: bool,
}

fn profile(category: FailureCategory, stage: FailureStage) -> Profile {
    use FailureCategory as C;
    use FailureDomain as D;
    use FailureMechanism as M;
    use RepairOwner as O;
    use UserAction as A;

    let p = |mechanism, domain, owner, action, retryable| Profile {
        mechanism,
        domain,
        owner,
        action,
        retryable,
    };
    match category {
        C::ContextLength => p(
            M::ProviderRejection,
            D::CrossBoundary,
            O::Integrator,
            A::ReduceContext,
            false,
        ),
        C::ModelNotFound => p(
            M::ProviderRejection,
            D::ProviderControlPlane,
            O::User,
            A::ChooseAnotherModel,
            false,
        ),
        C::ContentFiltered => p(
            M::PolicyRejection,
            D::PolicyAdmission,
            O::User,
            A::Rephrase,
            false,
        ),
        C::InvalidRequest => p(
            M::ProviderRejection,
            D::ClientProduct,
            O::Integrator,
            A::FixRequest,
            false,
        ),
        C::Authentication => p(
            M::ProviderRejection,
            D::ClientEnvironment,
            O::User,
            A::CheckCredentials,
            false,
        ),
        C::InsufficientQuota => p(
            M::ProviderRejection,
            D::ProviderControlPlane,
            O::User,
            A::AddCredits,
            false,
        ),
        C::RateLimit => p(
            M::RateLimited,
            D::ProviderControlPlane,
            O::Nobody,
            A::WaitAndRetry,
            true,
        ),
        C::Server => p(
            M::ProviderUnavailable,
            D::ProviderControlPlane,
            O::Provider,
            A::WaitAndRetry,
            true,
        ),
        C::EmptyOutput => p(
            M::EmptyResponse,
            D::CrossBoundary,
            O::Provider,
            A::Retry,
            true,
        ),
        C::Timeout => {
            let mechanism = match stage {
                FailureStage::FirstTokenWait => M::FirstTokenTimeout,
                FailureStage::MidStream => M::StreamIdleTimeout,
                FailureStage::PostToolResume => M::PostToolResumeTimeout,
                FailureStage::ToolOutstanding => M::ToolTimeout,
            };
            p(mechanism, D::CrossBoundary, O::Nobody, A::Retry, true)
        }
        C::Network => p(
            M::TransportFailure,
            D::CrossBoundary,
            O::Nobody,
            A::CheckNetwork,
            true,
        ),
        C::ToolError => p(M::ToolFailure, D::ClientProduct, O::Tool, A::FixTool, false),
        C::ResourceNotFound => p(
            M::ProviderRejection,
            D::ClientProduct,
            O::Integrator,
            A::FixRequest,
            false,
        ),
        C::InvalidResponse | C::Streaming => p(
            M::ProtocolError,
            D::CrossBoundary,
            O::Integrator,
            A::ReportBug,
            false,
        ),
        C::Configuration => p(
            M::Misconfiguration,
            D::ClientEnvironment,
            O::User,
            A::FixConfiguration,
            false,
        ),
        // The model broke the transcript's framing. A retry would show the
        // user the same text again, so it is not offered.
        C::OutputRejected => p(
            M::ProtocolError,
            D::CrossBoundary,
            O::Provider,
            A::Rephrase,
            false,
        ),
        // The model said it was done and the file is not there: the request
        // (prompt, tools, contract) needs fixing, not a blind retry.
        C::OutputContract => p(
            M::DeliverableMissing,
            D::ClientProduct,
            O::Integrator,
            A::FixRequest,
            false,
        ),
        C::Cancelled => p(M::Cancelled, D::ClientProduct, O::Nobody, A::None, false),
        C::Aborted => p(M::UserAbort, D::PolicyAdmission, O::Nobody, A::None, false),
        C::LimitReached => p(
            M::LimitReached,
            D::ClientProduct,
            O::User,
            A::RaiseLimit,
            false,
        ),
        _ => p(
            M::Unknown,
            D::CrossBoundary,
            O::Integrator,
            A::ReportBug,
            false,
        ),
    }
}

/// The final attempt: `(attempt number, start index)`.
fn final_attempt(events: &[AgentEvent]) -> (u32, usize) {
    let mut attempt = 1;
    let mut start = 0;
    let mut seen_turn = false;
    let mut prev: Option<u32> = None;
    for (i, event) in events.iter().enumerate() {
        if let AgentEvent::TurnStarted { turn } = event {
            let boundary = *turn == 1 || prev.is_some_and(|p| *turn <= p);
            if boundary {
                if seen_turn {
                    attempt += 1;
                }
                start = i;
            }
            seen_turn = true;
            prev = Some(*turn);
        }
    }
    (attempt, start)
}

fn is_model_output(event: &AgentEvent) -> bool {
    matches!(
        event,
        AgentEvent::TextDelta { .. }
            | AgentEvent::ThinkingDelta { .. }
            | AgentEvent::ToolCallStarted { .. }
            | AgentEvent::ThinkingTokens { .. }
            | AgentEvent::ToolCallArgsDelta { .. }
            | AgentEvent::ToolCallTarget { .. }
            | AgentEvent::ToolCallReady { .. }
            | AgentEvent::ToolInFlight { .. }
    )
}

/// What the final attempt's events say, independent of the error.
struct Shape<'a> {
    stage: FailureStage,
    turn: Option<u32>,
    turn_stop: Option<TurnStop>,
    final_turn_output: bool,
    last_error: Option<(&'a str, bool)>,
    last_tool_failed: bool,
    deliverable: Option<&'a DeliverableCheck>,
}

fn shape(attempt: &[AgentEvent]) -> Shape<'_> {
    let final_turn = attempt
        .iter()
        .rposition(|e| matches!(e, AgentEvent::TurnStarted { .. }))
        .unwrap_or(0);

    let mut outstanding = BTreeSet::new();
    let mut last_was_tool_result = false;
    let mut last_tool_failed = false;
    let mut last_error = None;
    let mut deliverable = None;
    for event in attempt {
        match event {
            AgentEvent::ToolCallReady { call_id, .. } => {
                outstanding.insert(call_id.as_str());
            }
            AgentEvent::ToolFinished { call_id, result } => {
                outstanding.remove(call_id.as_str());
                last_was_tool_result = true;
                last_tool_failed = result.is_error;
            }
            AgentEvent::Error { message, retryable } => {
                last_error = Some((message.as_str(), *retryable));
            }
            AgentEvent::RunVerdict { verdict } => deliverable = verdict.deliverable.as_ref(),
            e if is_model_output(e) => last_was_tool_result = false,
            _ => {}
        }
    }

    let tail = &attempt[final_turn..];
    let final_turn_output = tail.iter().any(is_model_output);
    let turn = match tail.first() {
        Some(AgentEvent::TurnStarted { turn }) => Some(*turn),
        _ => None,
    };
    let turn_stop = tail.iter().rev().find_map(|e| match e {
        AgentEvent::TurnFinished { stop, .. } => Some(*stop),
        _ => None,
    });

    let stage = if !outstanding.is_empty() {
        FailureStage::ToolOutstanding
    } else if last_was_tool_result {
        FailureStage::PostToolResume
    } else if !final_turn_output {
        FailureStage::FirstTokenWait
    } else {
        FailureStage::MidStream
    };

    Shape {
        stage,
        turn,
        turn_stop,
        final_turn_output,
        last_error,
        last_tool_failed,
        deliverable,
    }
}

fn stop_name(stop: TurnStop) -> &'static str {
    match stop {
        TurnStop::ToolUse => "tool_use",
        TurnStop::EndTurn => "end_turn",
        TurnStop::Finished => "finished",
        TurnStop::Steps => "steps",
        TurnStop::Budget => "budget",
        TurnStop::Aborted => "aborted",
        TurnStop::Interrupted => "interrupted",
        TurnStop::LoopDetected => "loop_detected",
        TurnStop::OutputRejected => "output_rejected",
        TurnStop::TimedOut => "timed_out",
    }
}

/// The partial verdict each evidence source produces.
struct Finding {
    category: FailureCategory,
    code: String,
    detail: String,
    level: EvidenceLevel,
    retryable: Option<bool>,
}

/// Classifies a failed run from its events and the error `run` returned.
///
/// Pure: same input, same verdict. See the [module docs](self) for the
/// evidence order, the attempt boundary and the stage rules.
pub fn classify_run(events: &[AgentEvent], error: Option<&CosmosError>) -> RunFailure {
    let (attempt, attempt_start) = final_attempt(events);
    let shape = shape(&events[attempt_start..]);
    let mut evidence = FailureEvidence {
        attempt,
        attempt_start,
        turn: shape.turn,
        turn_stop: shape.turn_stop,
        ..FailureEvidence::default()
    };

    let finding = if let Some(err) = error {
        let class = classify_error(err);
        evidence.error_variant = Some(err.variant_name().to_owned());
        evidence.http_status = err.http_status();
        evidence.retry_after_ms = err
            .retry_after()
            .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX));
        match class.rule {
            Some(rule) => {
                evidence.text_source = Some(TextSource::Error);
                let code = format!("pattern.{rule}");
                evidence.pattern_rule = Some(rule);
                Finding {
                    category: class.category,
                    code,
                    detail: err.to_string(),
                    level: EvidenceLevel::TextPattern,
                    retryable: None,
                }
            }
            None => {
                let code = match evidence.http_status {
                    Some(status) => format!("cosmos.{}.{status}", err.variant_name()),
                    None => format!("cosmos.{}", err.variant_name()),
                };
                let level = match class.category {
                    FailureCategory::InvalidResponse | FailureCategory::Streaming => {
                        EvidenceLevel::ProtocolError
                    }
                    _ => EvidenceLevel::StructuredCode,
                };
                Finding {
                    category: class.category,
                    code,
                    detail: err.to_string(),
                    level,
                    retryable: Some(err.is_retryable()),
                }
            }
        }
    } else if let Some((message, retryable)) = shape.last_error {
        match classify_text(message) {
            Some(rule) => {
                evidence.text_source = Some(TextSource::ErrorEvent);
                evidence.pattern_rule = Some(rule.id.clone());
                Finding {
                    category: rule.category,
                    code: format!("pattern.{}", rule.id),
                    detail: message.to_owned(),
                    level: EvidenceLevel::TextPattern,
                    retryable: None,
                }
            }
            None => Finding {
                category: FailureCategory::Unknown,
                code: "agent.error".into(),
                detail: message.to_owned(),
                level: EvidenceLevel::LifecycleSignal,
                retryable: Some(retryable),
            },
        }
    } else if let Some(check) = shape.deliverable.filter(|d| d.failed()) {
        Finding {
            category: FailureCategory::OutputContract,
            code: format!("contract.{}", check.status_name()),
            detail: check
                .detail
                .clone()
                .unwrap_or_else(|| format!("the run did not deliver {}", check.path)),
            level: EvidenceLevel::LifecycleSignal,
            retryable: Some(false),
        }
    } else {
        lifecycle(&shape)
    };

    let labels = profile(finding.category, shape.stage);
    RunFailure {
        v: RUN_FAILURE_VERSION,
        category: finding.category,
        code: finding.code,
        detail: finding.detail,
        stage: shape.stage,
        mechanism: labels.mechanism,
        domain: labels.domain,
        evidence_level: finding.level,
        evidence,
        repair_owner: labels.owner,
        retryable: finding.retryable.unwrap_or(labels.retryable),
        user_action: labels.action,
        classifier_version: classifier_version(),
    }
}

/// The verdict when there is no error and no error event.
fn lifecycle(shape: &Shape<'_>) -> Finding {
    use FailureCategory as C;
    let found = |category, code: String, detail: &str| Finding {
        category,
        code,
        detail: detail.to_owned(),
        level: EvidenceLevel::LifecycleSignal,
        retryable: None,
    };

    // `ToolUse` means another turn was due, so the run did not end there.
    if let Some(stop) = shape.turn_stop.filter(|s| *s != TurnStop::ToolUse) {
        let code = format!("stop.{}", stop_name(stop));
        return match stop {
            TurnStop::Interrupted => found(C::Cancelled, code, "the run was interrupted"),
            TurnStop::Aborted => found(C::Aborted, code, "an approval aborted the run"),
            TurnStop::Steps => found(C::LimitReached, code, "the run hit its step cap"),
            TurnStop::Budget => found(C::LimitReached, code, "the run hit its budget"),
            TurnStop::LoopDetected => found(
                C::LimitReached,
                code,
                "the loop guard halted a run that was not making progress",
            ),
            // Our own limit, not a transient fault: retrying hits it again.
            TurnStop::TimedOut => found(C::LimitReached, code, "the run hit its deadline"),
            TurnStop::OutputRejected => found(
                C::OutputRejected,
                code,
                "the model wrote a line that would read as another turn",
            ),
            _ if !shape.final_turn_output => {
                found(C::EmptyOutput, code, "the model returned no output")
            }
            _ => Finding {
                level: EvidenceLevel::None,
                ..found(C::Unknown, code, "the run ended normally")
            },
        };
    }

    match shape.stage {
        FailureStage::ToolOutstanding => found(
            C::Unknown,
            "lifecycle.tool_outstanding".into(),
            "the run ended while a tool call was outstanding",
        ),
        FailureStage::PostToolResume if shape.last_tool_failed => found(
            C::ToolError,
            "lifecycle.tool_error".into(),
            "the run ended after a failed tool call",
        ),
        _ => Finding {
            level: EvidenceLevel::None,
            ..found(
                C::Unknown,
                "agent.terminated_unknown".into(),
                "the run ended without a recorded cause",
            )
        },
    }
}
