//! Typed questions for a person: scoped answers, timeout policy, a
//! schema-keyed answer cache, and an idempotent two-step confirm.
//!
//! Approvals ([`approval`](crate::approval)) ask one yes/no question about a
//! tool call. This module asks anything: a form, a choice, a confirmation.
//! Everything here is a data-only IR (005) except the [`AnswerCache`] trait
//! and its in-memory store; the asking itself, which needs the loop's event
//! channel, is in `gate` (feature `agent`).
//!
//! - [`HumanInputRequest`] says what to ask, for how long the answer stays
//!   valid ([`InputScope`]), and what happens when nobody answers in time
//!   ([`OnTimeout`]).
//! - [`HumanInputResponse`] carries the values and who supplied them
//!   ([`RespondedBy`]).
//! - [`AnswerCache`] remembers user answers under a [`CacheKey`] that includes
//!   [`schema_digest`]: change the schema and the cached answer no longer
//!   matches, so the person is asked again.
//! - [`Questionnaire`] collects several answers: [`Questionnaire::remaining`]
//!   is pure, [`Questionnaire::draft`] opens a short-lived [`Draft`], and
//!   [`Confirmations::confirm`] is idempotent by answer digest.
//!
//! ```rust
//! use cosmos_llm_tool::human_input::{
//!     AnswerCache, CacheKey, HumanInputRequest, InputScope, MemoryAnswerCache, ScopeIds,
//! };
//! use serde_json::json;
//!
//! let req = HumanInputRequest::choice("q1", "Which palette?", ["dusk", "neon"])
//!     .with_key("palette")
//!     .with_scope(InputScope::Conversation);
//! let ids = ScopeIds::new("run-1", "conv-7", "/repo");
//! let cache = MemoryAnswerCache::new();
//! cache.put(CacheKey::for_request(&req, &ids), json!("dusk"));
//!
//! // Same question, same schema: a hit.
//! assert_eq!(cache.get(&CacheKey::for_request(&req, &ids)), Some(json!("dusk")));
//! // A new option changes the schema, so the old answer no longer applies.
//! let changed = HumanInputRequest::choice("q2", "Which palette?", ["dusk", "neon", "noon"])
//!     .with_key("palette")
//!     .with_scope(InputScope::Conversation);
//! assert_eq!(cache.get(&CacheKey::for_request(&changed, &ids)), None);
//! ```

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};

mod questionnaire;
mod schema;

#[cfg(feature = "agent")]
mod gate;

pub use questionnaire::{
    Collected, ConfirmError, Confirmation, Confirmations, Draft, Question, Questionnaire, DRAFT_TTL,
};
pub use schema::validate_answer;

#[cfg(feature = "agent")]
pub use gate::{ask_user_tool, Asker, FnAsker, HumanInputGate, NoAsker, ASK_USER_TOOL};

/// What sort of question a [`HumanInputRequest`] is. Frontends pick a widget
/// by it; the answer's shape is always the request's `schema`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum InputKind {
    /// Several fields, described by an object schema.
    #[default]
    Form,
    /// One of a list of options (an `enum` schema).
    Choice,
    /// Yes or no (a boolean schema).
    Confirmation,
    /// Sign in somewhere; the answer is whatever the frontend reports back.
    OauthPrompt,
    /// A tool-call approval, the yes/no question of
    /// [`ApprovalRequest`](crate::ApprovalRequest) asked as a typed one.
    Approval,
}

/// How long an answer stays valid, and so which cache entries can answer a
/// request.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum InputScope {
    /// This run only (one user input, run to completion).
    #[default]
    Run,
    /// The whole conversation (a session and its resumes).
    Conversation,
    /// Every conversation in the project.
    Project,
}

/// What happens when nobody answers within the request's timeout.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum OnTimeout {
    /// Fail the request with [`InputError::TimedOut`].
    #[default]
    Abort,
    /// Resolve with the request's `default` (`responded_by: timeout`). With no
    /// default this behaves as [`OnTimeout::Abort`].
    Default,
    /// Resolve with no values (`responded_by: timeout`, `values: null`).
    Skip,
}

/// One question for a person.
///
/// `id` names this asking (for a tool-raised request, the call id); `key`
/// names the question itself and is what the cache matches on, so two askings
/// of the same question share an answer. `key` defaults to `id`.
///
/// # Examples
///
/// ```rust
/// use std::time::Duration;
/// use cosmos_llm_tool::human_input::{HumanInputRequest, OnTimeout};
/// use serde_json::json;
///
/// let req = HumanInputRequest::confirmation("c1", "Deploy to staging?")
///     .with_timeout(Duration::from_secs(30), OnTimeout::Default)
///     .with_default(json!(false));
/// assert_eq!(req.cache_key(), "c1");
/// assert_eq!(req.schema, json!({"type": "boolean"}));
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct HumanInputRequest {
    /// This asking's id.
    pub id: String,
    /// The question's stable identity for the cache; `id` when absent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    /// The widget to show.
    #[serde(default)]
    pub kind: InputKind,
    /// The question, in words.
    pub prompt: String,
    /// A JSON Schema for the answer. `null` accepts anything.
    #[serde(default)]
    pub schema: Value,
    /// How long the answer stays valid.
    #[serde(default)]
    pub scope: InputScope,
    /// How long to wait, in milliseconds. Absent waits for ever.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
    /// What happens on timeout.
    #[serde(default)]
    pub on_timeout: OnTimeout,
    /// The answer to use on timeout ([`OnTimeout::Default`]) or when nobody
    /// can be asked at all.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<Value>,
    /// Context the frontend shows with the prompt (an approval's call, a
    /// diff). Not part of the cache key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<Value>,
}

impl HumanInputRequest {
    /// A request of `kind` with no schema, run scope and no timeout.
    pub fn new(id: impl Into<String>, kind: InputKind, prompt: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            key: None,
            kind,
            prompt: prompt.into(),
            schema: Value::Null,
            scope: InputScope::Run,
            timeout_ms: None,
            on_timeout: OnTimeout::Abort,
            default: None,
            detail: None,
        }
    }

    /// A form whose answer matches `schema`.
    pub fn form(id: impl Into<String>, prompt: impl Into<String>, schema: Value) -> Self {
        Self::new(id, InputKind::Form, prompt).with_schema(schema)
    }

    /// A choice among `options`; the answer is one of them.
    pub fn choice<I, S>(id: impl Into<String>, prompt: impl Into<String>, options: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        let options: Vec<Value> = options
            .into_iter()
            .map(|o| Value::String(o.into()))
            .collect();
        Self::new(id, InputKind::Choice, prompt)
            .with_schema(json!({"type": "string", "enum": options}))
    }

    /// A yes/no question; the answer is a boolean.
    pub fn confirmation(id: impl Into<String>, prompt: impl Into<String>) -> Self {
        Self::new(id, InputKind::Confirmation, prompt).with_schema(json!({"type": "boolean"}))
    }

    /// The approval question for a tool call, as a typed request: a choice of
    /// `allow`, `allow_always`, `deny` or `abort`, with the request itself in
    /// `detail`. The answer maps back onto a [`Decision`](crate::Decision).
    #[cfg(feature = "agent")]
    pub fn from_approval(req: &crate::ApprovalRequest) -> Self {
        let mut out = Self::new(
            req.call_id.clone(),
            InputKind::Approval,
            format!("Allow {}?", req.tool),
        )
        .with_key(format!("approval:{}", req.tool))
        .with_schema(json!({
            "type": "string",
            "enum": ["allow", "allow_always", "deny", "abort"],
        }));
        out.detail = serde_json::to_value(req).ok();
        out
    }

    /// Sets the cache key.
    #[must_use]
    pub fn with_key(mut self, key: impl Into<String>) -> Self {
        self.key = Some(key.into());
        self
    }

    /// Sets the answer schema.
    #[must_use]
    pub fn with_schema(mut self, schema: Value) -> Self {
        self.schema = schema;
        self
    }

    /// Sets how long the answer stays valid.
    #[must_use]
    pub fn with_scope(mut self, scope: InputScope) -> Self {
        self.scope = scope;
        self
    }

    /// Waits at most `timeout`, then applies `on_timeout`.
    #[must_use]
    pub fn with_timeout(mut self, timeout: Duration, on_timeout: OnTimeout) -> Self {
        self.timeout_ms = Some(u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX));
        self.on_timeout = on_timeout;
        self
    }

    /// Sets the default answer.
    #[must_use]
    pub fn with_default(mut self, default: Value) -> Self {
        self.default = Some(default);
        self
    }

    /// Sets the frontend-only context.
    #[must_use]
    pub fn with_detail(mut self, detail: Value) -> Self {
        self.detail = Some(detail);
        self
    }

    /// The key the cache matches on: `key`, else `id`.
    pub fn cache_key(&self) -> &str {
        self.key.as_deref().unwrap_or(&self.id)
    }

    /// The timeout as a duration.
    pub fn timeout(&self) -> Option<Duration> {
        self.timeout_ms.map(Duration::from_millis)
    }

    /// [`schema_digest`] of this request's schema.
    pub fn schema_digest(&self) -> String {
        schema_digest(&self.schema)
    }
}

/// Who supplied a [`HumanInputResponse`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum RespondedBy {
    /// The person answered.
    User,
    /// An earlier answer to the same question and schema, in scope.
    Cache,
    /// Nobody could be asked (headless), so the request's default was used.
    Default,
    /// Nobody answered in time; the default was used, or the request skipped.
    Timeout,
}

/// The answer to a [`HumanInputRequest`].
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::human_input::{HumanInputResponse, RespondedBy};
/// use serde_json::json;
///
/// let r = HumanInputResponse::new(json!(true), RespondedBy::User);
/// assert_eq!(serde_json::to_value(&r).unwrap(), json!({"values": true, "responded_by": "user"}));
/// assert!(HumanInputResponse::skipped().values.is_none());
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct HumanInputResponse {
    /// The answer, matching the request's schema. `None` when skipped.
    #[serde(default)]
    pub values: Option<Value>,
    /// Who supplied it.
    pub responded_by: RespondedBy,
}

impl HumanInputResponse {
    /// A response with `values`.
    pub fn new(values: Value, responded_by: RespondedBy) -> Self {
        Self {
            values: Some(values),
            responded_by,
        }
    }

    /// The response for a request skipped on timeout.
    pub fn skipped() -> Self {
        Self {
            values: None,
            responded_by: RespondedBy::Timeout,
        }
    }
}

/// What the person (or the frontend on their behalf) said. This is what a
/// frontend sends back; the gate turns it into a [`HumanInputResponse`] or an
/// [`InputError`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum UserAnswer {
    /// The answer.
    Answered {
        /// The values, to be checked against the schema.
        values: Value,
    },
    /// The person dismissed the question.
    Declined {
        /// Why, in words the model can act on.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    /// Nobody can be asked (a headless run). The request's default is used if
    /// it has one.
    Unavailable,
}

impl UserAnswer {
    /// An answer with `values`.
    pub fn answered(values: Value) -> Self {
        Self::Answered { values }
    }
}

/// Why a request got no usable answer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, thiserror::Error)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum InputError {
    /// The person dismissed the question.
    #[error("the user declined to answer{}", reason.as_deref().map(|r| format!(": {r}")).unwrap_or_default())]
    Declined {
        /// Their reason.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    /// Nobody answered in time and the policy said abort (or there was no
    /// default to fall back on).
    #[error("no answer within {after_ms} ms")]
    TimedOut {
        /// The timeout.
        after_ms: u64,
    },
    /// Nobody can be asked and the request has no default.
    #[error("no one is available to answer, and the question has no default")]
    Unavailable,
    /// The answer did not match the schema.
    #[error("the answer does not match the schema: {message}")]
    Invalid {
        /// What was wrong.
        message: String,
    },
    /// The run was interrupted while waiting.
    #[error("interrupted while waiting for an answer")]
    Interrupted,
}

/// The ids of the current run, conversation and project, which a cache key
/// takes according to the request's [`InputScope`].
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ScopeIds {
    /// The run id.
    pub run: String,
    /// The conversation (session) id.
    pub conversation: String,
    /// The project id (a workspace path, a repository name).
    pub project: String,
}

impl ScopeIds {
    /// The three ids.
    pub fn new(
        run: impl Into<String>,
        conversation: impl Into<String>,
        project: impl Into<String>,
    ) -> Self {
        Self {
            run: run.into(),
            conversation: conversation.into(),
            project: project.into(),
        }
    }

    /// The id for `scope`.
    pub fn id(&self, scope: InputScope) -> &str {
        match scope {
            InputScope::Run => &self.run,
            InputScope::Conversation => &self.conversation,
            InputScope::Project => &self.project,
        }
    }

    /// Sets the id for `scope`.
    pub fn set(&mut self, scope: InputScope, id: impl Into<String>) {
        let slot = match scope {
            InputScope::Run => &mut self.run,
            InputScope::Conversation => &mut self.conversation,
            InputScope::Project => &mut self.project,
        };
        *slot = id.into();
    }
}

/// Where a cached answer lives: `(scope, scope_id, request key,
/// schema_digest)`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct CacheKey {
    /// The scope the answer was given for.
    pub scope: InputScope,
    /// That scope's id.
    pub scope_id: String,
    /// The request's [`cache_key`](HumanInputRequest::cache_key).
    pub key: String,
    /// [`schema_digest`] of the schema the answer was checked against.
    pub schema_digest: String,
}

impl CacheKey {
    /// A key from its parts.
    pub fn new(
        scope: InputScope,
        scope_id: impl Into<String>,
        key: impl Into<String>,
        schema_digest: impl Into<String>,
    ) -> Self {
        Self {
            scope,
            scope_id: scope_id.into(),
            key: key.into(),
            schema_digest: schema_digest.into(),
        }
    }

    /// The key for `req` under `ids`.
    pub fn for_request(req: &HumanInputRequest, ids: &ScopeIds) -> Self {
        Self::new(
            req.scope,
            ids.id(req.scope),
            req.cache_key(),
            req.schema_digest(),
        )
    }
}

/// Stores answers the person gave, so the same question is not asked twice
/// within its scope.
///
/// Only user answers are stored (defaults and timeouts are not answers).
/// Writes are best effort: a store that fails to persist still answers from
/// memory, and the worst outcome is asking again.
pub trait AnswerCache: Send + Sync {
    /// The answer stored under `key`.
    fn get(&self, key: &CacheKey) -> Option<Value>;
    /// Stores `values` under `key`, replacing what was there.
    fn put(&self, key: CacheKey, values: Value);
}

/// An [`AnswerCache`] in memory, for the life of the process.
#[derive(Debug, Default)]
pub struct MemoryAnswerCache {
    entries: Mutex<HashMap<CacheKey, Value>>,
}

impl MemoryAnswerCache {
    /// An empty cache.
    pub fn new() -> Self {
        Self::default()
    }

    /// A cache holding `entries` (an earlier session's answers).
    pub fn seeded<I: IntoIterator<Item = (CacheKey, Value)>>(entries: I) -> Self {
        Self {
            entries: Mutex::new(entries.into_iter().collect()),
        }
    }

    /// How many answers are held.
    pub fn len(&self) -> usize {
        self.lock().len()
    }

    /// Whether nothing is held.
    pub fn is_empty(&self) -> bool {
        self.lock().is_empty()
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<CacheKey, Value>> {
        self.entries.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl AnswerCache for MemoryAnswerCache {
    fn get(&self, key: &CacheKey) -> Option<Value> {
        self.lock().get(key).cloned()
    }

    fn put(&self, key: CacheKey, values: Value) {
        self.lock().insert(key, values);
    }
}

/// A sha256 of `value` written with sorted object keys and no whitespace, as
/// lowercase hex. Key order and formatting do not change it; any change of
/// content does.
///
/// ```rust
/// use cosmos_llm_tool::human_input::schema_digest;
/// use serde_json::json;
///
/// let a = schema_digest(&json!({"type": "string", "enum": ["a", "b"]}));
/// let b = schema_digest(&serde_json::from_str(r#"{ "enum": ["a","b"], "type": "string" }"#).unwrap());
/// assert_eq!(a, b);
/// assert_eq!(a.len(), 64);
/// assert_ne!(a, schema_digest(&json!({"type": "string", "enum": ["b", "a"]})));
/// ```
pub fn schema_digest(value: &Value) -> String {
    let mut out = String::new();
    canonical(value, &mut out);
    hex(&Sha256::digest(out.as_bytes()))
}

pub(crate) fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    bytes.iter().fold(String::new(), |mut s, b| {
        let _ = write!(s, "{b:02x}");
        s
    })
}

fn canonical(value: &Value, out: &mut String) {
    match value {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            out.push('{');
            for (i, k) in keys.into_iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&Value::String(k.clone()).to_string());
                out.push(':');
                canonical(&map[k], out);
            }
            out.push('}');
        }
        Value::Array(items) => {
            out.push('[');
            for (i, v) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                canonical(v, out);
            }
            out.push(']');
        }
        scalar => out.push_str(&scalar.to_string()),
    }
}

/// Milliseconds since the Unix epoch, the time unit of [`Draft`].
pub fn unix_ms(t: SystemTime) -> u64 {
    t.duration_since(UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

/// `n` random bytes as hex, from the operating system.
pub(crate) fn random_hex(n: usize) -> String {
    let mut buf = vec![0u8; n];
    if getrandom::getrandom(&mut buf).is_err() {
        // No OS randomness: fall back to the clock and a process-unique
        // hasher. Not secret, but still unique enough to tell drafts apart.
        use std::hash::{BuildHasher, Hasher};
        let mut h = std::collections::hash_map::RandomState::new().build_hasher();
        h.write_u128(
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |d| d.as_nanos()),
        );
        let seed = h.finish().to_le_bytes();
        for (i, b) in buf.iter_mut().enumerate() {
            *b = seed[i % seed.len()] ^ (i as u8);
        }
    }
    hex(&buf)
}

/// Shorthand for a JSON object.
pub(crate) type Answers = Map<String, Value>;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn digest_ignores_key_order_at_every_depth() {
        let a: Value = serde_json::from_str(
            r#"{"properties":{"b":{"type":"string"},"a":{"type":"integer"}},"type":"object"}"#,
        )
        .unwrap();
        let b = json!({"type": "object", "properties": {"a": {"type": "integer"}, "b": {"type": "string"}}});
        assert_eq!(schema_digest(&a), schema_digest(&b));
        assert_ne!(schema_digest(&a), schema_digest(&json!({"type": "object"})));
        assert_ne!(schema_digest(&json!("1")), schema_digest(&json!(1)));
    }

    #[test]
    fn cache_keys_follow_the_scope() {
        let ids = ScopeIds::new("r1", "c1", "p1");
        let req = HumanInputRequest::confirmation("x", "ok?");
        assert_eq!(CacheKey::for_request(&req, &ids).scope_id, "r1");
        let req = req.with_scope(InputScope::Project).with_key("ok");
        let key = CacheKey::for_request(&req, &ids);
        assert_eq!((key.scope_id.as_str(), key.key.as_str()), ("p1", "ok"));
        let mut ids = ids;
        ids.set(InputScope::Run, "r2");
        assert_eq!(ids.id(InputScope::Run), "r2");
    }

    #[test]
    fn errors_read_well() {
        assert_eq!(
            InputError::Declined {
                reason: Some("busy".into())
            }
            .to_string(),
            "the user declined to answer: busy"
        );
        assert_eq!(
            InputError::Declined { reason: None }.to_string(),
            "the user declined to answer"
        );
        assert_eq!(
            serde_json::to_value(InputError::TimedOut { after_ms: 5 }).unwrap(),
            json!({"type": "timed_out", "after_ms": 5})
        );
    }

    #[test]
    fn random_hex_is_fresh() {
        let a = random_hex(24);
        assert_eq!(a.len(), 48);
        assert_ne!(a, random_hex(24));
    }
}
