//! Run-level retry and resume, driven end to end against the mock provider.
#![cfg(feature = "agent")]

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;

use cosmos_llm::providers::mock::{Chunking, MockProvider};
use cosmos_llm::providers::Provider;
use cosmos_llm::{
    CancellationToken, CompletionRequest, CompletionResponse, CompletionStream, ContentBlock,
    CosmosError, Message, Role,
};
use cosmos_llm_tool::run_retry::CONTINUATION_MESSAGE;
use cosmos_llm_tool::{
    event_channel, validate_history, AgentEvent, AgentLoop, Completer, Registry, RetryDecision,
    RetrySuppression, RunHandles, RunOutcome, RunRetry, RunRetryPolicy, ToolDefinition,
};
use futures_util::future::BoxFuture;
use retry_policy::SequenceRandomness;
use serde_json::json;

/// Drives a [`MockProvider`] through both entry points of [`Completer`].
struct Spy(MockProvider);

impl Completer for Spy {
    fn completion<'a>(
        &'a self,
        req: &'a CompletionRequest,
    ) -> BoxFuture<'a, Result<CompletionResponse, CosmosError>> {
        Box::pin(async move { Provider::completion(&self.0, req).await })
    }

    fn stream<'a>(
        &'a self,
        req: &'a CompletionRequest,
    ) -> BoxFuture<'a, Result<CompletionStream, CosmosError>> {
        Box::pin(async move { Provider::stream_completion(&self.0, req).await })
    }
}

fn timeout() -> CosmosError {
    CosmosError::Timeout {
        provider: "mock".into(),
        elapsed: Duration::from_secs(60),
    }
}

fn unavailable() -> CosmosError {
    CosmosError::Server {
        provider: "mock".into(),
        status: 503,
        message: "overloaded".into(),
    }
}

/// A real transport error, built without touching the network.
fn network() -> CosmosError {
    let source = reqwest::Client::new()
        .get("http://")
        .build()
        .expect_err("an empty host does not build");
    CosmosError::Network {
        provider: "mock".into(),
        source,
    }
}

/// A registry with one tool that counts its calls.
fn counting(name: &str, billable: bool) -> (Registry, Arc<AtomicUsize>) {
    let calls = Arc::new(AtomicUsize::new(0));
    let seen = calls.clone();
    let mut registry = Registry::new();
    registry.register(
        ToolDefinition::new(name)
            .billable(billable)
            .handler(move |_| {
                seen.fetch_add(1, Ordering::SeqCst);
                Ok(json!("done"))
            }),
    );
    (registry, calls)
}

fn retry() -> RunRetry {
    RunRetry::new(RunRetryPolicy::default()).with_randomness(SequenceRandomness::fixed(0.0))
}

async fn run(
    agent: &AgentLoop,
    client: &Spy,
    history: &mut Vec<Message>,
    retry: &RunRetry,
    cancel: CancellationToken,
) -> (Result<RunOutcome, CosmosError>, Vec<AgentEvent>) {
    let (tx, mut rx) = event_channel(4096);
    let handles = RunHandles::new().events(tx).cancel(cancel);
    let result = agent.run_with_retry(client, history, &handles, retry).await;
    drop(handles);
    let mut events = Vec::new();
    while let Some(e) = rx.recv().await {
        events.push(e);
    }
    (result, events)
}

fn decisions(events: &[AgentEvent]) -> Vec<(u32, RetryDecision)> {
    events
        .iter()
        .filter_map(|e| match e {
            AgentEvent::RetryDecided { attempt, decision } => Some((*attempt, decision.clone())),
            _ => None,
        })
        .collect()
}

#[tokio::test(start_paused = true)]
async fn a_timeout_before_the_first_token_retries_from_scratch() {
    let spy = Spy(MockProvider::new().fail_with(timeout).respond("hello"));
    let agent = AgentLoop::new(Registry::new()).with_model("m");
    let mut history = vec![Message::user("hi")];

    let (result, events) = run(
        &agent,
        &spy,
        &mut history,
        &retry(),
        CancellationToken::new(),
    )
    .await;

    assert_eq!(result.unwrap().text, "hello");
    assert_eq!(
        decisions(&events),
        vec![(1, RetryDecision::Retry { delay_ms: 250 })]
    );
    // Both requests saw the same history, and nothing was left behind.
    let requests = spy.0.requests();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].messages, requests[1].messages);
    assert_eq!(history.len(), 2);
    assert_eq!(history[1].text(), "hello");
}

#[tokio::test(start_paused = true)]
async fn a_failure_after_visible_output_stops() {
    let spy = Spy(MockProvider::new()
        .with_chunking(Chunking::PerWord)
        .fail_mid_stream_after("one two three", 1, unavailable)
        .respond("never sent"));
    let agent = AgentLoop::new(Registry::new()).with_model("m");
    let mut history = vec![Message::user("hi")];

    let (result, events) = run(
        &agent,
        &spy,
        &mut history,
        &retry(),
        CancellationToken::new(),
    )
    .await;

    assert!(matches!(
        result,
        Err(CosmosError::Server { status: 503, .. })
    ));
    assert_eq!(
        decisions(&events),
        vec![(
            1,
            RetryDecision::Stop {
                reason: RetrySuppression::UserVisibleOutputSeen
            }
        )]
    );
    assert_eq!(spy.0.requests().len(), 1);
}

#[tokio::test(start_paused = true)]
async fn a_transient_error_after_a_tool_result_resumes_without_repeating_it() {
    let (registry, calls) = counting("edit", false);
    let spy = Spy(MockProvider::new()
        .respond_with_tool_call("edit", json!({"path": "a.rs"}))
        .fail_with(unavailable)
        .respond("all done"));
    let agent = AgentLoop::new(registry).with_model("m");
    let mut history = vec![Message::user("fix it")];

    let (result, events) = run(
        &agent,
        &spy,
        &mut history,
        &retry(),
        CancellationToken::new(),
    )
    .await;

    assert_eq!(result.unwrap().text, "all done");
    assert_eq!(calls.load(Ordering::SeqCst), 1, "the tool ran once");
    assert_eq!(
        decisions(&events),
        vec![(
            1,
            RetryDecision::Resume {
                delay_ms: 250,
                message: CONTINUATION_MESSAGE.into()
            }
        )]
    );

    // The resumed request: user, assistant tool_use, its result, then the
    // continuation as a plain user turn. Every call is answered right after
    // it, which is what both Anthropic and OpenAI require; a user text after
    // tool results is a new `user` message for OpenAI (after `role: tool`)
    // and a following user turn for Anthropic.
    let requests = spy.0.requests();
    assert_eq!(requests.len(), 3);
    let resumed = &requests[2].messages;
    validate_history(resumed).unwrap();
    let roles: Vec<Role> = resumed.iter().map(|m| m.role).collect();
    assert_eq!(roles, [Role::User, Role::Assistant, Role::Tool, Role::User]);
    assert!(matches!(
        resumed[1].content[..],
        [ContentBlock::ToolUse { .. }]
    ));
    assert!(resumed[2].is_tool_result());
    assert_eq!(resumed[3].text(), CONTINUATION_MESSAGE);
    // The failed request carried the same transcript minus the continuation
    // (cache breakpoints move per request, so compare content only).
    let content = |ms: &[Message]| ms.iter().map(|m| m.content.clone()).collect::<Vec<_>>();
    assert_eq!(content(&requests[1].messages), content(&resumed[..3]));

    validate_history(&history).unwrap();
    assert_eq!(history.last().unwrap().text(), "all done");
}

#[tokio::test(start_paused = true)]
async fn a_billable_submit_that_failed_at_the_network_level_stops() {
    let (registry, calls) = counting("image", true);
    let spy = Spy(MockProvider::new()
        .respond_with_tool_call("image", json!({"prompt": "a cat"}))
        .fail_with(network)
        .respond("never sent"));
    let agent = AgentLoop::new(registry).with_model("m");
    let mut history = vec![Message::user("draw")];

    let (result, events) = run(
        &agent,
        &spy,
        &mut history,
        &retry(),
        CancellationToken::new(),
    )
    .await;

    assert!(matches!(result, Err(CosmosError::Network { .. })));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(
        decisions(&events),
        vec![(
            1,
            RetryDecision::Stop {
                reason: RetrySuppression::BillableNetworkRejection
            }
        )]
    );
    assert_eq!(spy.0.requests().len(), 2);
}

#[tokio::test(start_paused = true)]
async fn the_same_network_failure_resumes_without_a_billable_tool() {
    let (registry, calls) = counting("edit", false);
    let spy = Spy(MockProvider::new()
        .respond_with_tool_call("edit", json!({}))
        .fail_with(network)
        .respond("ok"));
    let agent = AgentLoop::new(registry).with_model("m");
    let mut history = vec![Message::user("go")];

    let (result, events) = run(
        &agent,
        &spy,
        &mut history,
        &retry(),
        CancellationToken::new(),
    )
    .await;

    assert_eq!(result.unwrap().text, "ok");
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert!(matches!(
        decisions(&events)[..],
        [(1, RetryDecision::Resume { .. })]
    ));
}

#[tokio::test(start_paused = true)]
async fn cancelling_during_the_wait_ends_with_the_original_error() {
    let spy = Spy(MockProvider::new()
        .fail_with(|| CosmosError::RateLimit {
            provider: "mock".into(),
            message: "slow down".into(),
            retry_after: Some(Duration::from_secs(30)),
        })
        .respond("never sent"));
    let agent = AgentLoop::new(Registry::new()).with_model("m");
    let mut history = vec![Message::user("hi")];
    let cancel = CancellationToken::new();
    let trigger = cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(1)).await;
        trigger.cancel();
    });

    let (result, events) = run(&agent, &spy, &mut history, &retry(), cancel).await;

    assert!(matches!(result, Err(CosmosError::RateLimit { .. })));
    assert_eq!(
        decisions(&events),
        vec![(1, RetryDecision::Retry { delay_ms: 30_000 })]
    );
    assert_eq!(spy.0.requests().len(), 1);
    assert_eq!(history.len(), 1);
}

#[tokio::test(start_paused = true)]
async fn the_attempt_limit_stops_a_second_failure() {
    let spy = Spy(MockProvider::new()
        .fail_times(2, timeout)
        .respond("never sent"));
    let agent = AgentLoop::new(Registry::new()).with_model("m");
    let mut history = vec![Message::user("hi")];

    let (result, events) = run(
        &agent,
        &spy,
        &mut history,
        &retry(),
        CancellationToken::new(),
    )
    .await;

    assert!(matches!(result, Err(CosmosError::Timeout { .. })));
    assert_eq!(
        decisions(&events),
        vec![
            (1, RetryDecision::Retry { delay_ms: 250 }),
            (
                2,
                RetryDecision::Stop {
                    reason: RetrySuppression::AttemptLimitReached
                }
            ),
        ]
    );
    assert_eq!(history.len(), 1);
}
