//! Asking: the cache check, the timeout policy, and the `ask_user` tool
//! (feature `agent`).

use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::future::BoxFuture;
use serde_json::{json, Value};
use tokio::sync::mpsc;

use super::{
    validate_answer, AnswerCache, CacheKey, HumanInputRequest, HumanInputResponse, InputError,
    InputKind, InputScope, MemoryAnswerCache, OnTimeout, RespondedBy, ScopeIds, UserAnswer,
};
use crate::parameter::ParameterDef;
use crate::{AgentEvent, ParameterType, ToolDefinition};

/// The name of the tool [`ask_user_tool`] builds.
pub const ASK_USER_TOOL: &str = "ask_user";

/// Puts a [`HumanInputRequest`] to a person and waits for their answer.
///
/// The gate applies the timeout: an asker just waits. A future dropped
/// before it completes (timeout, interrupt) must leave nothing behind.
pub trait Asker: Send + Sync {
    /// Asks `req`.
    fn ask<'a>(&'a self, req: &'a HumanInputRequest) -> BoxFuture<'a, UserAnswer>;
}

/// Nobody to ask: every request is [`UserAnswer::Unavailable`], so requests
/// with a default resolve to it and the rest fail. What a headless run uses.
#[derive(Debug, Clone, Copy, Default)]
pub struct NoAsker;

impl Asker for NoAsker {
    fn ask<'a>(&'a self, _req: &'a HumanInputRequest) -> BoxFuture<'a, UserAnswer> {
        Box::pin(async { UserAnswer::Unavailable })
    }
}

/// Wraps a synchronous closure as an [`Asker`], for scripted answers and
/// tests.
pub struct FnAsker<F>(F);

impl<F> FnAsker<F>
where
    F: Fn(&HumanInputRequest) -> UserAnswer + Send + Sync,
{
    /// Wraps `f`.
    pub fn new(f: F) -> Self {
        Self(f)
    }
}

impl<F> Asker for FnAsker<F>
where
    F: Fn(&HumanInputRequest) -> UserAnswer + Send + Sync,
{
    fn ask<'a>(&'a self, req: &'a HumanInputRequest) -> BoxFuture<'a, UserAnswer> {
        let answer = (self.0)(req);
        Box::pin(async move { answer })
    }
}

/// Answers requests from the cache when it can, asks otherwise, and applies
/// each request's timeout policy.
///
/// Per request:
///
/// 1. Look up `(scope, scope id, key, schema digest)` in the cache. A hit
///    resolves with `responded_by: cache` and nothing is shown.
/// 2. Otherwise emit [`AgentEvent::InputRequested`] and ask.
/// 3. An answer is checked against the schema and cached; a timeout applies
///    [`OnTimeout`]; `Unavailable` falls back on the default.
/// 4. Emit [`AgentEvent::InputResolved`] or [`AgentEvent::InputFailed`].
///
/// # Examples
///
/// ```rust
/// use std::sync::Arc;
/// use cosmos_llm_tool::human_input::{
///     FnAsker, HumanInputGate, HumanInputRequest, RespondedBy, UserAnswer,
/// };
/// use serde_json::json;
///
/// # tokio_test::block_on(async {
/// let gate = HumanInputGate::new(Arc::new(FnAsker::new(|_| UserAnswer::answered(json!(true)))));
/// let req = HumanInputRequest::confirmation("c1", "Ship it?");
/// let first = gate.request(&req, None).await.unwrap();
/// assert_eq!(first.responded_by, RespondedBy::User);
/// let again = gate.request(&req, None).await.unwrap();
/// assert_eq!(again.responded_by, RespondedBy::Cache);
/// # })
/// ```
pub struct HumanInputGate {
    asker: Arc<dyn Asker>,
    cache: Arc<dyn AnswerCache>,
    ids: Mutex<ScopeIds>,
    default_timeout: Option<(Duration, OnTimeout)>,
}

impl std::fmt::Debug for HumanInputGate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HumanInputGate")
            .field("ids", &self.scope_ids())
            .field("default_timeout", &self.default_timeout)
            .finish_non_exhaustive()
    }
}

impl HumanInputGate {
    /// A gate over `asker`, with an in-memory cache and empty scope ids.
    pub fn new(asker: Arc<dyn Asker>) -> Self {
        Self {
            asker,
            cache: Arc::new(MemoryAnswerCache::new()),
            ids: Mutex::new(ScopeIds::default()),
            default_timeout: None,
        }
    }

    /// Uses `cache` for answers.
    #[must_use]
    pub fn with_cache(mut self, cache: Arc<dyn AnswerCache>) -> Self {
        self.cache = cache;
        self
    }

    /// Sets the scope ids.
    #[must_use]
    pub fn with_scope_ids(self, ids: ScopeIds) -> Self {
        *self.lock_ids() = ids;
        self
    }

    /// The timeout and policy for requests that set none.
    #[must_use]
    pub fn with_default_timeout(mut self, timeout: Duration, on_timeout: OnTimeout) -> Self {
        self.default_timeout = Some((timeout, on_timeout));
        self
    }

    /// Changes one scope id, such as the run id when a new run starts.
    pub fn set_scope_id(&self, scope: InputScope, id: impl Into<String>) {
        self.lock_ids().set(scope, id);
    }

    /// The scope ids now.
    pub fn scope_ids(&self) -> ScopeIds {
        self.lock_ids().clone()
    }

    fn lock_ids(&self) -> std::sync::MutexGuard<'_, ScopeIds> {
        self.ids.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// `req` with the default timeout applied when it sets none.
    pub fn effective(&self, req: &HumanInputRequest) -> HumanInputRequest {
        let mut req = req.clone();
        if req.timeout_ms.is_none() {
            if let Some((timeout, on_timeout)) = self.default_timeout {
                req = req.with_timeout(timeout, on_timeout);
            }
        }
        req
    }

    /// Resolves `req`, sending its events on `events` when given.
    ///
    /// # Errors
    ///
    /// [`InputError`] when the request gets no usable answer: declined,
    /// timed out under [`OnTimeout::Abort`], nobody available and no default,
    /// or an answer that does not match the schema.
    pub async fn request(
        &self,
        req: &HumanInputRequest,
        events: Option<&mpsc::Sender<AgentEvent>>,
    ) -> Result<HumanInputResponse, InputError> {
        let req = self.effective(req);
        let key = CacheKey::for_request(&req, &self.scope_ids());
        if let Some(values) = self.cache.get(&key) {
            let response = HumanInputResponse::new(values, RespondedBy::Cache);
            send(events, resolved(&req, &response)).await;
            return Ok(response);
        }

        send(
            events,
            AgentEvent::InputRequested {
                request: req.clone(),
            },
        )
        .await;
        let answer = match req.timeout() {
            Some(limit) => tokio::time::timeout(limit, self.asker.ask(&req)).await.ok(),
            None => Some(self.asker.ask(&req).await),
        };
        let result = self.settle(&req, key, answer);
        match &result {
            Ok(response) => send(events, resolved(&req, response)).await,
            Err(error) => send(events, failed(&req, error.clone())).await,
        }
        result
    }

    fn settle(
        &self,
        req: &HumanInputRequest,
        key: CacheKey,
        answer: Option<UserAnswer>,
    ) -> Result<HumanInputResponse, InputError> {
        let Some(answer) = answer else {
            return match (req.on_timeout, &req.default) {
                (OnTimeout::Default, Some(d)) => {
                    Ok(HumanInputResponse::new(d.clone(), RespondedBy::Timeout))
                }
                (OnTimeout::Skip, _) => Ok(HumanInputResponse::skipped()),
                _ => Err(InputError::TimedOut {
                    after_ms: req.timeout_ms.unwrap_or(0),
                }),
            };
        };
        match answer {
            UserAnswer::Answered { values } => {
                validate_answer(&req.schema, &values)
                    .map_err(|message| InputError::Invalid { message })?;
                // Record only after success: a rejected answer is asked again.
                self.cache.put(key, values.clone());
                Ok(HumanInputResponse::new(values, RespondedBy::User))
            }
            UserAnswer::Declined { reason } => Err(InputError::Declined { reason }),
            UserAnswer::Unavailable => match &req.default {
                Some(d) => Ok(HumanInputResponse::new(d.clone(), RespondedBy::Default)),
                None => Err(InputError::Unavailable),
            },
        }
    }
}

fn resolved(req: &HumanInputRequest, response: &HumanInputResponse) -> AgentEvent {
    AgentEvent::InputResolved {
        request_id: req.id.clone(),
        response: response.clone(),
    }
}

fn failed(req: &HumanInputRequest, error: InputError) -> AgentEvent {
    AgentEvent::InputFailed {
        request_id: req.id.clone(),
        error,
    }
}

async fn send(events: Option<&mpsc::Sender<AgentEvent>>, event: AgentEvent) {
    if let Some(tx) = events {
        let _ = tx.send(event).await;
    }
}

/// The `ask_user` tool: the model asks the person one question through
/// `gate`, and the call waits for the answer.
///
/// Arguments: `prompt` (required), `kind` (`form`, `choice`,
/// `confirmation`; default `form`, or `choice` when `options` is given),
/// `options` (strings, for a choice), `schema` (a JSON Schema for a form),
/// `key` (a stable name, so the same question is answered from the cache)
/// and `scope` (`run`, `conversation`, `project`). The request id is the
/// call id. The result is the [`HumanInputResponse`]; a failure is an error
/// result naming why, which the model can act on.
///
/// Run inside [`AgentLoop`](crate::AgentLoop), the request and its answer
/// are sent as [`AgentEvent::InputRequested`] and
/// [`AgentEvent::InputResolved`] (or [`AgentEvent::InputFailed`]) on the
/// run's event channel. The tool is marked read-only: it changes nothing, so
/// a policy need not ask for approval before asking a question.
pub fn ask_user_tool(gate: Arc<HumanInputGate>) -> ToolDefinition {
    ToolDefinition::new(ASK_USER_TOOL)
        .description(
            "Ask the user a question and wait for the answer. Use it when you need a \
             decision or a fact only the user has; do not use it for things you can find \
             out yourself. Give `options` for a choice, or a JSON `schema` for a form. \
             Give a stable `key` for a question you may ask again.",
        )
        .param("prompt", ParameterType::String, true, "The question")
        .push_param(
            ParameterDef::new(
                "kind",
                ParameterType::String,
                false,
                "form, choice or confirmation",
            )
            .with_enum(vec![json!("form"), json!("choice"), json!("confirmation")]),
        )
        .param(
            "options",
            ParameterType::Array,
            false,
            "The choices, as strings (for kind choice)",
        )
        .param(
            "schema",
            ParameterType::Object,
            false,
            "A JSON Schema for the answer (for kind form)",
        )
        .param(
            "key",
            ParameterType::String,
            false,
            "A stable name for the question, so a repeat is answered from earlier",
        )
        .push_param(
            ParameterDef::new(
                "scope",
                ParameterType::String,
                false,
                "How long the answer holds: run, conversation or project",
            )
            .with_enum(vec![json!("run"), json!("conversation"), json!("project")]),
        )
        .read_only(true)
        .context_handler(move |params, ctx| {
            let gate = Arc::clone(&gate);
            Box::pin(async move {
                let req = request_from_args(&ctx.call_id, &params)?;
                let events = ctx.loop_events();
                let outcome = tokio::select! {
                    r = gate.request(&req, events) => r,
                    () = ctx.cancel.cancelled() => {
                        send(events, failed(&req, InputError::Interrupted)).await;
                        Err(InputError::Interrupted)
                    }
                };
                outcome
                    .map(|r| serde_json::to_value(r).unwrap_or(Value::Null))
                    .map_err(|e| e.to_string())
            })
        })
}

/// Lowers `ask_user` arguments into a request with id `call_id`.
fn request_from_args(call_id: &str, args: &Value) -> Result<HumanInputRequest, String> {
    let prompt = args["prompt"].as_str().ok_or("prompt must be a string")?;
    let options: Option<Vec<String>> = match &args["options"] {
        Value::Null => None,
        Value::Array(items) => Some(
            items
                .iter()
                .map(|v| match v {
                    Value::String(s) => s.clone(),
                    other => other.to_string(),
                })
                .collect(),
        ),
        _ => return Err("options must be an array of strings".into()),
    };
    let kind = match args["kind"].as_str() {
        Some("choice") => InputKind::Choice,
        Some("confirmation") => InputKind::Confirmation,
        Some("form") => InputKind::Form,
        Some(other) => return Err(format!("unknown kind {other:?}")),
        None if options.is_some() => InputKind::Choice,
        None => InputKind::Form,
    };
    let mut req = match (kind, options) {
        (InputKind::Choice, Some(options)) => HumanInputRequest::choice(call_id, prompt, options),
        (InputKind::Choice, None) => return Err("a choice needs options".into()),
        (InputKind::Confirmation, _) => HumanInputRequest::confirmation(call_id, prompt),
        (kind, _) => {
            HumanInputRequest::new(call_id, kind, prompt).with_schema(args["schema"].clone())
        }
    };
    if let Some(key) = args["key"].as_str() {
        req = req.with_key(key);
    }
    req.scope = match args["scope"].as_str() {
        None | Some("run") => InputScope::Run,
        Some("conversation") => InputScope::Conversation,
        Some("project") => InputScope::Project,
        Some(other) => return Err(format!("unknown scope {other:?}")),
    };
    Ok(req)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn args_lower_into_requests() {
        let r = request_from_args("c1", &json!({"prompt": "Pick", "options": ["a", "b"]})).unwrap();
        assert_eq!(r.kind, InputKind::Choice);
        assert_eq!(r.schema["enum"], json!(["a", "b"]));
        assert_eq!(r.id, "c1");

        let r = request_from_args(
            "c2",
            &json!({"prompt": "Name?", "schema": {"type": "string"}, "key": "name",
                    "scope": "project"}),
        )
        .unwrap();
        assert_eq!(
            (r.kind, r.scope, r.cache_key()),
            (InputKind::Form, InputScope::Project, "name")
        );

        let r = request_from_args("c3", &json!({"prompt": "Ok?", "kind": "confirmation"})).unwrap();
        assert_eq!(r.schema, json!({"type": "boolean"}));

        assert!(request_from_args("c", &json!({"prompt": "x", "kind": "choice"})).is_err());
        assert!(request_from_args("c", &json!({"prompt": "x", "scope": "galaxy"})).is_err());
        assert!(request_from_args("c", &json!({})).is_err());
    }
}
