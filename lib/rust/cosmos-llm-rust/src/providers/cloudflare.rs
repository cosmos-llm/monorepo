use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use reqwest::Client as HttpClient;
use serde_json::{json, Value};

use crate::error::CosmosError;
use crate::extraction::{Extraction, ExtractionRequest};
use crate::providers::openai::{
    choices_from_body, parse_openai_chunk, usage_from_openai, OpenAiProvider,
};
use crate::providers::{
    map_openai_error, retry_after_from_headers, stream_from_response, transport_error,
    CompletionStream, Provider,
};
use crate::types::{CompletionRequest, CompletionResponse};

/// The OpenAI-compatible API root for an account; `{}` is the account id.
pub const BASE_URL_TEMPLATE: &str = "https://api.cloudflare.com/client/v4/accounts/{}/ai/v1";

/// Name this provider reports from [`Provider::name`] and attaches to errors.
const PROVIDER_NAME: &str = "cloudflare";

/// Workers AI model ids live under `@cf/<author>/`; a bare extraction model
/// name is Cloudflare's own.
const EXTRACTION_NAMESPACE: &str = "@cf/cloudflare/";

/// Provider implementation for Cloudflare Workers AI, over its REST API.
///
/// Chat and streaming use Workers AI's OpenAI-compatible endpoint
/// (`.../ai/v1/chat/completions`) with `@cf/...` model ids, so request and
/// response shapes match [`OpenAiProvider`]. [`Provider::extract`] calls an
/// extraction model, Clairic by default, on the native `.../ai/run/<model>`
/// route.
///
/// Requests are per account. The account id is the constructor's, else
/// `CLOUDFLARE_ACCOUNT_ID` or `CLLM__CLOUDFLARE__ACCOUNT_ID`. The API token
/// is the constructor's, else `CLOUDFLARE_API_TOKEN`,
/// `CLLM__CLOUDFLARE__API_KEY` or `CLOUDFLARE_AUTH_TOKEN`.
///
/// [`CloudflareProvider::with_base_url`] (or `CLOUDFLARE_AI_BASE_URL`)
/// replaces the OpenAI-compatible root, for AI Gateway
/// (`https://gateway.ai.cloudflare.com/v1/<account>/<gateway>/workers-ai/v1`);
/// the run route is that root without its trailing `/v1`.
///
/// Workers AI has no OpenAI-style model list, so [`Provider::models`]
/// returns an error.
///
/// # Examples
///
/// ```no_run
/// use cosmos_llm::providers::cloudflare::CloudflareProvider;
/// use cosmos_llm::providers::Provider;
/// use cosmos_llm::extraction::{ExtractionRequest, FieldSpec, FieldType};
///
/// # tokio_test::block_on(async {
/// let provider = CloudflareProvider::new(Some("cf-token".into()), Some("acct".into()));
/// let req = ExtractionRequest::new("Paid $12.40 on 3 May")
///     .field("amount", FieldSpec::new(FieldType::Number));
/// let x = provider.extract(&req).await.unwrap();
/// println!("{:?}", x.get("amount"));
/// # })
/// ```
pub struct CloudflareProvider {
    api_key: Option<String>,
    account_id: Option<String>,
    base_url: Option<String>,
    http: HttpClient,
}

fn env(names: &[&str]) -> Option<String> {
    names.iter().find_map(|n| std::env::var(n).ok())
}

impl CloudflareProvider {
    /// Creates a new [`CloudflareProvider`].
    ///
    /// `None` for either argument falls back to the environment (see the
    /// type docs). The API root is `CLOUDFLARE_AI_BASE_URL` when set, else
    /// built from the account id; with neither, requests fail with
    /// [`CosmosError::Configuration`].
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm::providers::cloudflare::CloudflareProvider;
    ///
    /// # std::env::remove_var("CLOUDFLARE_AI_BASE_URL");
    /// # std::env::remove_var("CLLM__CLOUDFLARE__BASE_URL");
    /// let provider = CloudflareProvider::new(Some("cf-token".into()), Some("acct".into()));
    /// assert_eq!(
    ///     provider.base_url(),
    ///     Some("https://api.cloudflare.com/client/v4/accounts/acct/ai/v1")
    /// );
    /// ```
    pub fn new(api_key: Option<String>, account_id: Option<String>) -> Self {
        let api_key = api_key.or_else(|| {
            env(&[
                "CLOUDFLARE_API_TOKEN",
                "CLLM__CLOUDFLARE__API_KEY",
                "CLOUDFLARE_AUTH_TOKEN",
            ])
        });
        let account_id =
            account_id.or_else(|| env(&["CLOUDFLARE_ACCOUNT_ID", "CLLM__CLOUDFLARE__ACCOUNT_ID"]));
        let base_url = env(&["CLOUDFLARE_AI_BASE_URL", "CLLM__CLOUDFLARE__BASE_URL"])
            .map(|u| u.trim_end_matches('/').to_owned())
            .or_else(|| account_id.as_deref().map(Self::account_base_url));
        Self {
            api_key,
            account_id,
            base_url,
            http: HttpClient::new(),
        }
    }

    /// The OpenAI-compatible root for `account_id`.
    pub fn account_base_url(account_id: &str) -> String {
        BASE_URL_TEMPLATE.replace("{}", account_id)
    }

    /// Points the provider at a different OpenAI-compatible root (builder
    /// pattern). Any trailing slash is trimmed.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm::providers::cloudflare::CloudflareProvider;
    ///
    /// let provider = CloudflareProvider::new(Some("k".into()), None)
    ///     .with_base_url("https://gateway.ai.cloudflare.com/v1/acct/gw/workers-ai/v1/");
    /// assert_eq!(
    ///     provider.run_base_url().unwrap(),
    ///     "https://gateway.ai.cloudflare.com/v1/acct/gw/workers-ai"
    /// );
    /// ```
    #[must_use]
    pub fn with_base_url(mut self, base_url: impl Into<String>) -> Self {
        self.base_url = Some(base_url.into().trim_end_matches('/').to_owned());
        self
    }

    /// The OpenAI-compatible root requests go to, if one is known.
    pub fn base_url(&self) -> Option<&str> {
        self.base_url.as_deref()
    }

    /// The account id, if one is known.
    pub fn account_id(&self) -> Option<&str> {
        self.account_id.as_deref()
    }

    /// The root of the native `run/<model>` route: the base URL without its
    /// trailing `/v1`.
    ///
    /// # Errors
    ///
    /// [`CosmosError::Configuration`] when no base URL or account id is known.
    pub fn run_base_url(&self) -> Result<&str, CosmosError> {
        let base = self.resolved_base_url()?;
        Ok(base.strip_suffix("/v1").unwrap_or(base))
    }

    /// The `run/<model>` path for an extraction model: `clairic` becomes
    /// `run/@cf/cloudflare/clairic`; a full `@cf/...` id is kept.
    pub fn extract_path(model: &str) -> String {
        if model.starts_with('@') {
            format!("run/{model}")
        } else {
            format!("run/{EXTRACTION_NAMESPACE}{model}")
        }
    }

    fn resolved_base_url(&self) -> Result<&str, CosmosError> {
        self.base_url
            .as_deref()
            .ok_or_else(|| CosmosError::Configuration {
                provider: PROVIDER_NAME.to_owned(),
                message: "Cloudflare needs an account id: pass one, or export \
                          CLOUDFLARE_ACCOUNT_ID"
                    .to_owned(),
            })
    }

    fn resolved_key(&self) -> Result<&str, CosmosError> {
        self.api_key
            .as_deref()
            .ok_or_else(|| CosmosError::Authentication {
                provider: PROVIDER_NAME.to_owned(),
                message: "Cloudflare API token not set. Export CLOUDFLARE_API_TOKEN or \
                          CLLM__CLOUDFLARE__API_KEY."
                    .to_owned(),
            })
    }

    /// OpenAI's chat completions body, plus the request's extra fields.
    fn build_body(req: &CompletionRequest, stream: bool) -> Result<Value, CosmosError> {
        let mut body = OpenAiProvider::build_body(req, stream)?;
        for (key, value) in &req.extra {
            body[key.as_str()] = value.clone();
        }
        Ok(body)
    }

    fn map_response(body: Value) -> Result<CompletionResponse, CosmosError> {
        let id = body["id"].as_str().map(str::to_owned);
        let model = body["model"].as_str().map(str::to_owned);
        let choices = choices_from_body(PROVIDER_NAME, &body)?;
        let usage = body["usage"]
            .is_object()
            .then(|| usage_from_openai(&body["usage"]));
        Ok(CompletionResponse {
            id,
            model,
            choices,
            usage,
            route: None,
        })
    }

    /// Maps an error response to a [`CosmosError`].
    ///
    /// The OpenAI-compatible endpoints send OpenAI's envelope; the REST API
    /// sends `{"success": false, "errors": [{"code", "message"}]}`. The
    /// second is rewritten into the first and classified by
    /// [`map_openai_error`].
    fn handle_error(status: u16, body: &Value, retry_after: Option<Duration>) -> CosmosError {
        if body["error"].is_object() {
            return map_openai_error(PROVIDER_NAME, status, body, retry_after);
        }
        let message = body["errors"]
            .as_array()
            .filter(|e| !e.is_empty())
            .map(|errors| {
                errors
                    .iter()
                    .map(|e| match (e["code"].as_i64(), e["message"].as_str()) {
                        (Some(code), Some(msg)) => format!("{code}: {msg}"),
                        (None, Some(msg)) => msg.to_owned(),
                        _ => e.to_string(),
                    })
                    .collect::<Vec<_>>()
                    .join("; ")
            });
        let message = message.or_else(|| body["error"].as_str().map(str::to_owned));
        map_openai_error(
            PROVIDER_NAME,
            status,
            &json!({ "error": { "message": message } }),
            retry_after,
        )
    }

    fn network_error(source: reqwest::Error) -> CosmosError {
        transport_error(PROVIDER_NAME, source)
    }

    /// POSTs `body` to `url` and returns the parsed JSON of a 2xx response.
    async fn post_json(&self, url: String, body: &Value) -> Result<Value, CosmosError> {
        let key = self.resolved_key()?;
        let resp = self
            .http
            .post(url)
            .bearer_auth(key)
            .json(body)
            .send()
            .await
            .map_err(Self::network_error)?;

        let status = resp.status().as_u16();
        let retry_after = retry_after_from_headers(resp.headers());
        let json: Value = resp.json().await.unwrap_or(Value::Null);
        if (200..300).contains(&status) {
            Ok(json)
        } else {
            Err(Self::handle_error(status, &json, retry_after))
        }
    }
}

impl Provider for CloudflareProvider {
    fn completion<'a>(
        &'a self,
        req: &'a CompletionRequest,
    ) -> Pin<Box<dyn Future<Output = Result<CompletionResponse, CosmosError>> + Send + 'a>> {
        Box::pin(async move {
            let body = Self::build_body(req, false)?;
            let url = format!("{}/chat/completions", self.resolved_base_url()?);
            Self::map_response(self.post_json(url, &body).await?)
        })
    }

    fn stream_completion<'a>(
        &'a self,
        req: &'a CompletionRequest,
    ) -> Pin<Box<dyn Future<Output = Result<CompletionStream, CosmosError>> + Send + 'a>> {
        Box::pin(async move {
            let key = self.resolved_key()?;
            let body = Self::build_body(req, true)?;
            let url = format!("{}/chat/completions", self.resolved_base_url()?);
            let resp = self
                .http
                .post(url)
                .bearer_auth(key)
                .header("accept", "text/event-stream")
                .json(&body)
                .send()
                .await
                .map_err(Self::network_error)?;

            let status = resp.status().as_u16();
            if !(200..300).contains(&status) {
                let retry_after = retry_after_from_headers(resp.headers());
                let json: Value = resp.json().await.unwrap_or(Value::Null);
                return Err(Self::handle_error(status, &json, retry_after));
            }

            Ok(stream_from_response(PROVIDER_NAME, resp, |data| {
                parse_openai_chunk(PROVIDER_NAME, data)
            }))
        })
    }

    fn supports_streaming(&self) -> bool {
        true
    }

    fn extract<'a>(
        &'a self,
        req: &'a ExtractionRequest,
    ) -> Pin<Box<dyn Future<Output = Result<Extraction, CosmosError>> + Send + 'a>> {
        Box::pin(async move {
            req.validate(PROVIDER_NAME)?;
            let url = format!(
                "{}/{}",
                self.run_base_url()?,
                Self::extract_path(&req.model)
            );
            let body = self.post_json(url, &req.to_wire()).await?;
            Extraction::from_wire(PROVIDER_NAME, &req.model, &body)
        })
    }

    fn supports_extraction(&self) -> bool {
        true
    }

    fn name(&self) -> &str {
        PROVIDER_NAME
    }

    fn base_url(&self) -> Option<&str> {
        self.base_url.as_deref()
    }

    fn models<'a>(
        &'a self,
    ) -> Pin<Box<dyn Future<Output = Result<Vec<String>, CosmosError>> + Send + 'a>> {
        Box::pin(async move {
            Err(CosmosError::InvalidRequest {
                provider: PROVIDER_NAME.to_owned(),
                message: "Workers AI has no OpenAI-style model list; see \
                          https://developers.cloudflare.com/workers-ai/models/"
                    .to_owned(),
                param: None,
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn provider() -> CloudflareProvider {
        CloudflareProvider {
            api_key: Some("cf-token".to_owned()),
            account_id: Some("acct".to_owned()),
            base_url: Some(CloudflareProvider::account_base_url("acct")),
            http: HttpClient::new(),
        }
    }

    #[test]
    fn reports_name_and_capabilities() {
        let p = provider();
        assert_eq!(p.name(), "cloudflare");
        assert!(p.supports_streaming());
        assert!(p.supports_extraction());
        assert_eq!(p.account_id(), Some("acct"));
    }

    #[test]
    fn run_route_drops_the_v1_suffix() {
        let p = provider();
        assert_eq!(
            p.run_base_url().unwrap(),
            "https://api.cloudflare.com/client/v4/accounts/acct/ai"
        );
    }

    #[test]
    fn extract_path_namespaces_bare_names() {
        assert_eq!(
            CloudflareProvider::extract_path("clairic"),
            "run/@cf/cloudflare/clairic"
        );
        assert_eq!(
            CloudflareProvider::extract_path("@cf/cloudflare/clairic"),
            "run/@cf/cloudflare/clairic"
        );
    }

    #[test]
    fn no_account_is_a_configuration_error() {
        let mut p = provider();
        p.base_url = None;
        let err = p.run_base_url().unwrap_err();
        assert!(matches!(err, CosmosError::Configuration { .. }));
        assert_eq!(err.provider(), "cloudflare");
    }

    #[test]
    fn rest_api_errors_are_read_from_the_errors_list() {
        let body = json!({"success": false, "errors": [{"code": 5006, "message": "unknown key"}]});
        let err = CloudflareProvider::handle_error(400, &body, None);
        assert!(matches!(err, CosmosError::InvalidRequest { .. }));
        assert!(err.to_string().contains("5006: unknown key"), "{err}");

        let auth = json!({"success": false, "errors": [{"code": 10000, "message": "Authentication error"}]});
        let err = CloudflareProvider::handle_error(401, &auth, None);
        assert!(matches!(err, CosmosError::Authentication { .. }));
    }

    #[test]
    fn openai_shaped_errors_are_classified_as_openai_ones() {
        let body = json!({"error": {"message": "slow down"}});
        let err = CloudflareProvider::handle_error(429, &body, Some(Duration::from_secs(2)));
        assert!(err.is_retryable());
        assert_eq!(err.retry_after(), Some(Duration::from_secs(2)));
    }

    #[test]
    fn build_body_carries_extra_fields() {
        let mut req = CompletionRequest::new(
            "@cf/meta/llama-3.3-70b-instruct-fp8-fast",
            vec![crate::types::Message::user("hi")],
        );
        req.extra.insert("seed".to_owned(), json!(7));
        let body = CloudflareProvider::build_body(&req, false).unwrap();
        assert_eq!(body["seed"], 7);
        assert_eq!(body["model"], "@cf/meta/llama-3.3-70b-instruct-fp8-fast");
    }
}
