//! The client checks its egress policy before every request, and a denial
//! sends nothing.

use cosmos_llm::{
    Client, CompletionRequest, CosmosError, EgressDenial, EgressPolicy, EgressRoute, Message,
};

const OK_BODY: &str = r#"{"id":"c-1","choices":[{"index":0,
    "message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}]}"#;

async fn server_expecting(hits: usize) -> (mockito::ServerGuard, mockito::Mock) {
    let mut server = mockito::Server::new_async().await;
    let mock = server
        .mock("POST", "/v1/chat/completions")
        .with_status(200)
        .with_header("content-type", "application/json")
        .with_body(OK_BODY)
        .expect(hits)
        .create_async()
        .await;
    (server, mock)
}

fn reason(err: CosmosError) -> EgressDenial {
    match err {
        CosmosError::EgressDenied { provider, reason } => {
            assert_eq!(provider, "openai");
            reason
        }
        other => panic!("expected EgressDenied, got {other}"),
    }
}

#[tokio::test]
async fn default_policy_changes_nothing() {
    let (server, mock) = server_expecting(1).await;
    let client = Client::new_with_base_url("openai", "sk-test", format!("{}/v1", server.url()))
        .unwrap()
        .with_model("gpt-4o");
    assert_eq!(client.complete("hi").await.unwrap(), "ok");
    mock.assert_async().await;
}

#[tokio::test]
async fn allowlisted_url_with_query_and_fragment_is_sent() {
    let (server, mock) = server_expecting(1).await;
    let base = format!("{}/v1", server.url());
    let client = Client::new_with_base_url("openai", "sk-test", &base)
        .unwrap()
        .with_model("gpt-4o")
        .with_egress_policy(
            EgressPolicy::allowlist()
                .allow_base_url(format!("{base}/?x=1#a"))
                .allow_model("gpt-4o"),
        );
    assert_eq!(client.complete("hi").await.unwrap(), "ok");
    mock.assert_async().await;
}

#[tokio::test]
async fn denied_requests_never_reach_the_server() {
    let (server, mock) = server_expecting(0).await;
    let base = format!("{}/v1", server.url());
    let client = Client::new_with_base_url("openai", "sk-test", &base).unwrap();

    let disabled = Client::new_with_base_url("openai", "sk-test", &base)
        .unwrap()
        .with_egress_policy(EgressPolicy::disabled());
    let req = || CompletionRequest::new("gpt-4o", vec![Message::user("hi")]);
    assert_eq!(
        reason(disabled.completion(req()).await.unwrap_err()),
        EgressDenial::Disabled
    );

    let wrong_model = client.with_egress_policy(
        EgressPolicy::allowlist()
            .allow_base_url(&base)
            .allow_model("gpt-4o-mini"),
    );
    assert_eq!(
        reason(wrong_model.completion(req()).await.unwrap_err()),
        EgressDenial::ModelNotAllowed {
            model: "gpt-4o".into()
        }
    );
    let err = wrong_model.stream_completion(req()).await.err().unwrap();
    assert!(!err.is_retryable());
    assert!(matches!(reason(err), EgressDenial::ModelNotAllowed { .. }));

    let no_listing = Client::new_with_base_url("openai", "sk-test", &base)
        .unwrap()
        .with_egress_policy(
            EgressPolicy::allowlist()
                .allow_base_url(&base)
                .deny_route(EgressRoute::Models),
        );
    assert_eq!(
        reason(no_listing.models().await.unwrap_err()),
        EgressDenial::RouteDenied {
            route: EgressRoute::Models
        }
    );
    // `model_info` falls back to the built-in table instead of failing.
    assert!(no_listing.model_info("gpt-4o").await.is_ok());

    mock.assert_async().await;
}

#[cfg(feature = "mock")]
#[tokio::test]
async fn allowlist_denies_a_provider_without_a_base_url() {
    use cosmos_llm::providers::mock::MockProvider;

    let client = Client::from_provider(Box::new(MockProvider::new().respond("hi")))
        .with_model("mock-model")
        .with_egress_policy(EgressPolicy::allowlist().allow_model("mock-model"));
    match client.complete("x").await.unwrap_err() {
        CosmosError::EgressDenied { reason, .. } => {
            assert_eq!(reason, EgressDenial::BaseUrlUnknown);
        }
        other => panic!("unexpected {other}"),
    }
}
