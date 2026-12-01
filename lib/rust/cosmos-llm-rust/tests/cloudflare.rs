//! The Cloudflare Workers AI provider against a mock server: chat over the
//! OpenAI-compatible root, extraction (Clairic) over the native run route.

use cosmos_llm::{
    Client, CompletionRequest, CosmosError, EgressPolicy, EgressRoute, ExtractionRequest,
    FieldSpec, FieldType, Message,
};
use mockito::Matcher;
use serde_json::json;

const RUN_PATH: &str = "/ai/run/@cf/cloudflare/clairic";

fn clairic_body() -> serde_json::Value {
    json!({
        "model": "clairic-27b",
        "answers": {
            "total": {"type": "number", "value": 1234.5, "confidence": 0.97, "span": [27, 36]},
            "due": {"type": "date", "value": null, "guess": "2026-03-03", "confidence": 0.41}
        },
        "truncated": false,
        "usage": {"input_tokens": 120, "output_tokens": 9, "passes": 2}
    })
}

/// A client whose OpenAI-compatible root is `<server>/ai/v1`, as for an
/// account, so the run route is `<server>/ai/run/...`.
fn client(server: &mockito::Server) -> Client {
    Client::new_with_base_url("cloudflare", "cf-token", format!("{}/ai/v1", server.url())).unwrap()
}

fn invoice() -> ExtractionRequest {
    ExtractionRequest::new("Acme invoice. Total due: $1,234.50 by March 3.")
        .field(
            "total",
            FieldSpec::new(FieldType::Number).with("decimals", json!(2)),
        )
        .field("due", FieldSpec::new(FieldType::Date))
        .with_reference_date("2026-01-01")
}

#[tokio::test]
async fn extract_posts_fields_and_reads_answers() {
    let mut server = mockito::Server::new_async().await;
    let mock = server
        .mock("POST", RUN_PATH)
        .match_header("authorization", "Bearer cf-token")
        .match_body(Matcher::Json(json!({
            "model": "clairic",
            "state": "Acme invoice. Total due: $1,234.50 by March 3.",
            "fields": {"total": {"type": "number", "decimals": 2}, "due": {"type": "date"}},
            "reference_date": "2026-01-01"
        })))
        .with_header("content-type", "application/json")
        .with_body(clairic_body().to_string())
        .create_async()
        .await;

    let x = client(&server).extract(invoice()).await.unwrap();

    mock.assert_async().await;
    assert_eq!(x.model.as_deref(), Some("clairic-27b"));
    assert_eq!(x.provider.as_deref(), Some("cloudflare"));
    assert_eq!(x.get("total"), Some(&json!(1234.5)));
    assert_eq!(x.get("due"), None);
    assert_eq!(x.answer("due").unwrap().guess, Some(json!("2026-03-03")));
    assert_eq!(x.tokens(), Some(120));
}

#[tokio::test]
async fn extract_unwraps_the_cloudflare_envelope() {
    let mut server = mockito::Server::new_async().await;
    server
        .mock("POST", RUN_PATH)
        .with_header("content-type", "application/json")
        .with_body(json!({"result": clairic_body(), "success": true, "errors": []}).to_string())
        .create_async()
        .await;

    let x = client(&server).extract(invoice()).await.unwrap();
    assert_eq!(x.get("total"), Some(&json!(1234.5)));
}

#[tokio::test]
async fn extract_errors_read_the_errors_list() {
    let mut server = mockito::Server::new_async().await;
    server
        .mock("POST", RUN_PATH)
        .with_status(400)
        .with_header("content-type", "application/json")
        .with_body(
            json!({"success": false, "errors": [{"code": 5006, "message": "fields.due: unknown key"}]})
                .to_string(),
        )
        .create_async()
        .await;

    let err = client(&server).extract(invoice()).await.unwrap_err();
    assert!(matches!(err, CosmosError::InvalidRequest { .. }), "{err:?}");
    assert!(err.to_string().contains("unknown key"), "{err}");
    assert_eq!(err.provider(), "cloudflare");
}

#[tokio::test]
async fn extract_rejects_an_empty_request_before_sending() {
    let server = mockito::Server::new_async().await;
    let err = client(&server)
        .extract(ExtractionRequest::new("x"))
        .await
        .unwrap_err();
    assert!(matches!(err, CosmosError::InvalidRequest { .. }));
}

#[tokio::test]
async fn extract_honours_the_egress_policy() {
    let server = mockito::Server::new_async().await;
    let client = client(&server)
        .with_egress_policy(EgressPolicy::allowlist().deny_route(EgressRoute::Extraction));
    let err = client.extract(invoice()).await.unwrap_err();
    assert!(matches!(err, CosmosError::EgressDenied { .. }), "{err:?}");
}

#[tokio::test]
async fn other_providers_have_no_extraction() {
    let err = Client::new("openai", "sk-test")
        .unwrap()
        .extract(invoice())
        .await
        .unwrap_err();
    assert!(matches!(err, CosmosError::InvalidRequest { .. }));
    assert_eq!(err.provider(), "openai");
}

#[tokio::test]
async fn completion_uses_the_openai_compatible_root() {
    let mut server = mockito::Server::new_async().await;
    let model = "@cf/meta/llama-3.3-70b-instruct-fp8-fast";
    let mock = server
        .mock("POST", "/ai/v1/chat/completions")
        .match_header("authorization", "Bearer cf-token")
        .match_body(Matcher::PartialJson(json!({"model": model})))
        .with_header("content-type", "application/json")
        .with_body(
            json!({"choices": [{"message": {"role": "assistant", "content": "Hi there"}}]})
                .to_string(),
        )
        .create_async()
        .await;

    let resp = client(&server)
        .completion(CompletionRequest::new(model, vec![Message::user("Hi")]))
        .await
        .unwrap();

    mock.assert_async().await;
    assert_eq!(resp.text(), "Hi there");
}

#[tokio::test]
async fn workers_ai_resolves_as_an_alias() {
    let client = Client::new_with_base_url("workers_ai", "k", "http://localhost:1/ai/v1").unwrap();
    assert!(client.can_stream());
}
