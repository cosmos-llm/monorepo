use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use reqwest::Client as HttpClient;
use serde_json::{json, Value};

use crate::error::CosmosError;
use crate::providers::openai::{
    choices_from_body, parse_openai_chunk, usage_from_openai, OpenAiProvider, WireOptions,
};
use crate::providers::{
    map_openai_error, retry_after_from_headers, stream_from_response, transport_error,
    CompletionStream, Provider,
};
use crate::reasoning::ReasoningEffort;
use crate::types::{CompletionRequest, CompletionResponse};

/// Default API root, used unless overridden by
/// [`IsoquantProvider::with_base_url`] or the `ISOQUANT_BASE_URL`
/// environment variable.
pub const DEFAULT_BASE_URL: &str = "https://api.isoquant.ai/v1";

/// Name this provider reports from [`Provider::name`] and attaches to errors.
const PROVIDER_NAME: &str = "isoquant";

/// Provider implementation for the Isoquant inference API.
///
/// Isoquant serves open-weight models (GLM, DeepSeek) behind an
/// OpenAI-compatible chat completions endpoint, so request and response
/// shapes match [`OpenAiProvider`]. Which OpenAI fields a request may use
/// depends on the model; `GET /v1/models` lists the ids an account can call.
///
/// Reads the API key from `ISOQUANT_API_KEY` or `CLLM__ISOQUANT__API_KEY`
/// when none is supplied at construction.
///
/// # Reasoning
///
/// The `reasoning_effort` levels Isoquant accepts depend on the model, and
/// [`Reasoning`](crate::Reasoning) efforts are rounded to them:
///
/// | Model | Accepts | `Minimal`/`Low` | `Medium` | `High` |
/// |---|---|---|---|---|
/// | `glm-*` | `low`, `high`, `max` (default `max`) | `low` | `high` | `max` |
/// | others, e.g. `deepseek-*` | `none`, `low`, `high` (default `high`) | `low` | `high` | `high` |
///
/// `Reasoning::Off` sends nothing, so the model's default applies. DeepSeek
/// models can turn reasoning off with `"reasoning_effort": "none"` in the
/// request's extra fields; GLM models cannot.
///
/// # Zero data retention
///
/// [`IsoquantProvider::with_zero_data_retention`] sends
/// `Isoquant-ZDR: required` on every request.
///
/// # Examples
///
/// ```no_run
/// use cosmos_llm::providers::isoquant::IsoquantProvider;
/// use cosmos_llm::providers::Provider;
/// use cosmos_llm::types::{CompletionRequest, Message};
///
/// # tokio_test::block_on(async {
/// let provider = IsoquantProvider::new(Some("iq-test".into()));
/// let req = CompletionRequest::new(
///     "deepseek-v4.1-flash-1017-fast",
///     vec![Message::user("Hello")],
/// );
/// // let resp = provider.completion(&req).await.unwrap();
/// # })
/// ```
pub struct IsoquantProvider {
    api_key: Option<String>,
    base_url: String,
    zero_data_retention: bool,
    http: HttpClient,
}

impl IsoquantProvider {
    /// Creates a new [`IsoquantProvider`].
    ///
    /// When `api_key` is `None`, the provider falls back to the
    /// `ISOQUANT_API_KEY` or `CLLM__ISOQUANT__API_KEY` environment variables.
    /// The API root defaults to [`DEFAULT_BASE_URL`] unless
    /// `ISOQUANT_BASE_URL` or `CLLM__ISOQUANT__BASE_URL` is set.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm::providers::isoquant::IsoquantProvider;
    /// let provider = IsoquantProvider::new(None);
    /// ```
    pub fn new(api_key: Option<String>) -> Self {
        let key = api_key
            .or_else(|| std::env::var("ISOQUANT_API_KEY").ok())
            .or_else(|| std::env::var("CLLM__ISOQUANT__API_KEY").ok());
        Self {
            api_key: key,
            base_url: std::env::var("ISOQUANT_BASE_URL")
                .or_else(|_| std::env::var("CLLM__ISOQUANT__BASE_URL"))
                .unwrap_or_else(|_| DEFAULT_BASE_URL.to_owned()),
            zero_data_retention: false,
            http: HttpClient::new(),
        }
    }

    /// Points the provider at a different API root (builder pattern).
    ///
    /// Any trailing slash is trimmed.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm::providers::isoquant::IsoquantProvider;
    ///
    /// let provider = IsoquantProvider::new(Some("iq-test".into()))
    ///     .with_base_url("http://localhost:8080/v1/");
    /// assert_eq!(provider.base_url(), "http://localhost:8080/v1");
    /// ```
    pub fn with_base_url(mut self, base_url: impl Into<String>) -> Self {
        let url = base_url.into();
        self.base_url = url.trim_end_matches('/').to_owned();
        self
    }

    /// Returns the API root this provider sends requests to.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm::providers::isoquant::{IsoquantProvider, DEFAULT_BASE_URL};
    ///
    /// # std::env::remove_var("ISOQUANT_BASE_URL");
    /// # std::env::remove_var("CLLM__ISOQUANT__BASE_URL");
    /// let provider = IsoquantProvider::new(Some("iq-test".into()));
    /// assert_eq!(provider.base_url(), DEFAULT_BASE_URL);
    /// ```
    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    /// Requires zero data retention on every request (builder pattern).
    ///
    /// Sends the `Isoquant-ZDR: required` header. Off by default.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm::providers::isoquant::IsoquantProvider;
    ///
    /// let provider = IsoquantProvider::new(Some("iq-test".into()))
    ///     .with_zero_data_retention(true);
    /// ```
    pub fn with_zero_data_retention(mut self, required: bool) -> Self {
        self.zero_data_retention = required;
        self
    }

    fn resolved_key(&self) -> Result<&str, CosmosError> {
        self.api_key
            .as_deref()
            .ok_or_else(|| CosmosError::Authentication {
                provider: PROVIDER_NAME.to_owned(),
                message: "Isoquant API key not set. Export ISOQUANT_API_KEY or \
                          CLLM__ISOQUANT__API_KEY."
                    .to_owned(),
            })
    }

    /// Applies the bearer token and the optional ZDR header to a request.
    fn authorize(&self, mut req: reqwest::RequestBuilder, key: &str) -> reqwest::RequestBuilder {
        req = req.bearer_auth(key);
        if self.zero_data_retention {
            req = req.header("Isoquant-ZDR", "required");
        }
        req
    }

    /// The `reasoning_effort` value `model` accepts for an effort level.
    ///
    /// GLM models top out at `max` (their default); the rest at `high`. See
    /// the table on [`IsoquantProvider`].
    fn effort_str(model: &str, effort: ReasoningEffort) -> &'static str {
        let glm = model.to_ascii_lowercase().starts_with("glm-");
        match effort {
            ReasoningEffort::Minimal | ReasoningEffort::Low => "low",
            ReasoningEffort::Medium => "high",
            ReasoningEffort::High if glm => "max",
            ReasoningEffort::High => "high",
        }
    }

    /// Builds the JSON request body for the chat completions endpoint.
    ///
    /// Follows OpenAI's schema. Caller-supplied extra fields are written last,
    /// so they override anything set here.
    ///
    /// # Errors
    ///
    /// Returns [`CosmosError::InvalidRequest`] if a message cannot be
    /// represented, e.g. a tool result with no `tool_call_id`.
    fn build_body(req: &CompletionRequest, stream: bool) -> Result<Value, CosmosError> {
        let messages = OpenAiProvider::messages_to_wire(&req.messages, WireOptions::default())?;

        let mut body = json!({
            "model": req.model,
            "messages": messages,
        });

        if let Some(t) = req.temperature {
            body["temperature"] = json!(t);
        }
        if let Some(n) = req.max_tokens {
            body["max_tokens"] = json!(n);
        }
        if let Some(p) = req.top_p {
            body["top_p"] = json!(p);
        }
        if let Some(ref stop) = req.stop {
            body["stop"] = json!(stop);
        }
        if let Some(ref tools) = req.tools {
            body["tools"] = json!(tools);
        }
        if let Some(ref choice) = req.tool_choice {
            body["tool_choice"] = json!(choice);
        }
        if stream {
            body["stream"] = json!(true);
            body["stream_options"] = json!({ "include_usage": true });
        }
        if let Some(effort) = req.reasoning.and_then(|r| r.nearest_effort()) {
            body["reasoning_effort"] = json!(Self::effort_str(&req.model, effort));
        }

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
    /// Isoquant uses OpenAI's error envelope, so the shared
    /// [`map_openai_error`] classifies it.
    fn handle_error(status: u16, body: &Value, retry_after: Option<Duration>) -> CosmosError {
        map_openai_error(PROVIDER_NAME, status, body, retry_after)
    }

    /// Attributes a transport failure to this provider.
    fn network_error(source: reqwest::Error) -> CosmosError {
        transport_error(PROVIDER_NAME, source)
    }
}

impl Provider for IsoquantProvider {
    fn completion<'a>(
        &'a self,
        req: &'a CompletionRequest,
    ) -> Pin<Box<dyn Future<Output = Result<CompletionResponse, CosmosError>> + Send + 'a>> {
        Box::pin(async move {
            let key = self.resolved_key()?;
            let body = Self::build_body(req, false)?;

            let request = self.authorize(
                self.http
                    .post(format!("{}/chat/completions", self.base_url)),
                key,
            );
            let resp = request
                .json(&body)
                .send()
                .await
                .map_err(Self::network_error)?;

            let status = resp.status().as_u16();
            let retry_after = retry_after_from_headers(resp.headers());
            let json: Value = resp.json().await.map_err(Self::network_error)?;

            if (200..300).contains(&status) {
                Self::map_response(json)
            } else {
                Err(Self::handle_error(status, &json, retry_after))
            }
        })
    }

    fn stream_completion<'a>(
        &'a self,
        req: &'a CompletionRequest,
    ) -> Pin<Box<dyn Future<Output = Result<CompletionStream, CosmosError>> + Send + 'a>> {
        Box::pin(async move {
            let key = self.resolved_key()?;
            let body = Self::build_body(req, true)?;

            let request = self
                .authorize(
                    self.http
                        .post(format!("{}/chat/completions", self.base_url)),
                    key,
                )
                .header("accept", "text/event-stream");
            let resp = request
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

    fn name(&self) -> &str {
        PROVIDER_NAME
    }

    fn base_url(&self) -> Option<&str> {
        Some(&self.base_url)
    }

    fn models<'a>(
        &'a self,
    ) -> Pin<Box<dyn Future<Output = Result<Vec<String>, CosmosError>> + Send + 'a>> {
        Box::pin(async move {
            // The listing is public; with a key it shows the account's models.
            let mut request = self.http.get(format!("{}/models", self.base_url));
            if let Some(key) = self.api_key.as_deref() {
                request = self.authorize(request, key);
            }

            let resp = request.send().await.map_err(Self::network_error)?;

            let status = resp.status().as_u16();
            let retry_after = retry_after_from_headers(resp.headers());
            let json: Value = resp.json().await.map_err(Self::network_error)?;

            if !(200..300).contains(&status) {
                return Err(Self::handle_error(status, &json, retry_after));
            }
            Ok(json["data"]
                .as_array()
                .map(|models| {
                    models
                        .iter()
                        .filter_map(|m| m["id"].as_str().map(str::to_owned))
                        .collect()
                })
                .unwrap_or_default())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::reasoning::Reasoning;
    use crate::types::Message;

    /// Builds a provider with no environment fallback, so tests do not depend
    /// on the developer's shell.
    fn provider(key: Option<&str>) -> IsoquantProvider {
        IsoquantProvider {
            api_key: key.map(str::to_owned),
            base_url: DEFAULT_BASE_URL.to_owned(),
            zero_data_retention: false,
            http: HttpClient::new(),
        }
    }

    fn request() -> CompletionRequest {
        CompletionRequest::new("deepseek-v4.1-flash-1017-fast", vec![Message::user("hi")])
    }

    #[test]
    fn reports_name_and_streaming_support() {
        let p = provider(Some("iq-test"));
        assert_eq!(p.name(), "isoquant");
        assert!(p.supports_streaming());
    }

    #[test]
    fn reports_its_base_url_for_egress_checks() {
        let p = provider(Some("iq-test")).with_base_url("http://localhost:8080/v1/");
        assert_eq!(Provider::base_url(&p), Some("http://localhost:8080/v1"));
    }

    #[test]
    fn missing_key_is_an_authentication_error() {
        let err = provider(None).resolved_key().unwrap_err();
        assert!(matches!(err, CosmosError::Authentication { .. }));
        assert_eq!(err.provider(), "isoquant");
    }

    #[test]
    fn build_body_sets_stream_flags_only_when_streaming() {
        let plain = IsoquantProvider::build_body(&request(), false).unwrap();
        assert!(plain.get("stream").is_none());
        assert!(plain.get("stream_options").is_none());

        let streamed = IsoquantProvider::build_body(&request(), true).unwrap();
        assert_eq!(streamed["stream"], json!(true));
        assert_eq!(streamed["stream_options"]["include_usage"], true);
    }

    #[test]
    fn reasoning_rounds_to_the_levels_each_model_accepts() {
        use ReasoningEffort::{High, Low, Medium, Minimal};
        for (model, effort, expected) in [
            ("deepseek-v4.1-flash-1017-fast", Minimal, "low"),
            ("deepseek-v4.1-flash-1017-fast", Low, "low"),
            ("deepseek-v4.1-flash-1017-fast", Medium, "high"),
            ("deepseek-v4.1-flash-1017-fast", High, "high"),
            ("glm-5.3-flash", Minimal, "low"),
            ("glm-5.3-flash", Low, "low"),
            ("glm-5.3-flash", Medium, "high"),
            // GLM defaults to max; High must not ask for less than the default.
            ("glm-5.3-flash", High, "max"),
        ] {
            let req = CompletionRequest::new(model, vec![Message::user("hi")])
                .with_reasoning(Reasoning::effort(effort));
            let body = IsoquantProvider::build_body(&req, false).unwrap();
            assert_eq!(body["reasoning_effort"], expected, "{model} {effort:?}");
        }
    }

    #[test]
    fn reasoning_off_sends_nothing() {
        let req = request().with_reasoning(Reasoning::Off);
        let body = IsoquantProvider::build_body(&req, false).unwrap();
        assert!(body.get("reasoning_effort").is_none());
    }

    #[test]
    fn extra_fields_override_typed_ones() {
        let mut req = request().with_reasoning(Reasoning::effort(ReasoningEffort::High));
        req.extra
            .insert("reasoning_effort".to_owned(), json!("none"));
        let body = IsoquantProvider::build_body(&req, false).unwrap();
        assert_eq!(body["reasoning_effort"], "none");
    }

    #[test]
    fn map_response_reads_text_and_cached_usage() {
        let body = json!({
            "id": "cmpl-1",
            "model": "deepseek-v4.1-flash-1017-fast",
            "choices": [{
                "index": 0,
                "message": {"role": "assistant", "content": "Paris"},
                "finish_reason": "stop"
            }],
            "usage": {
                "prompt_tokens": 10,
                "completion_tokens": 2,
                "total_tokens": 12,
                "prompt_tokens_details": {"cached_tokens": 4}
            }
        });
        let resp = IsoquantProvider::map_response(body).unwrap();
        assert_eq!(resp.text(), "Paris");
        let usage = resp.usage.unwrap();
        assert_eq!(usage.prompt_tokens, 10);
        assert_eq!(usage.cache_read_tokens, Some(4));
        assert_eq!(usage.accounting, Some(crate::InputAccounting::Inclusive));
    }

    #[test]
    fn errors_are_attributed_to_isoquant() {
        let body = json!({"error": {"message": "slow down"}});
        let err = IsoquantProvider::handle_error(429, &body, Some(Duration::from_secs(3)));
        assert!(err.is_retryable());
        assert_eq!(err.provider(), "isoquant");
        assert_eq!(err.retry_after(), Some(Duration::from_secs(3)));
    }
}
