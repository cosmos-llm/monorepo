//! Failure categories, and the shared table that reads them out of provider
//! error text.
//!
//! A [`CosmosError`] already classifies one HTTP response by status code and
//! error type. Two things are missing for classifying a whole run:
//!
//! - A **category** that is plain data. [`FailureCategory`] has one value per
//!   `CosmosError` variant a caller can act on, plus a few (`empty_output`,
//!   `tool_error`, ...) that only show up at the run level. It serializes as
//!   a `snake_case` string, so stored verdicts and the pattern table can name
//!   it.
//! - A **text fallback** for the errors whose variant says little: a generic
//!   [`CosmosError::Api`], an OpenAI-compatible local server that reports a
//!   context overflow as a plain 400, or an error string that arrived with no
//!   error value at all. [`PatternMatcher`] runs the provider error pattern
//!   table over the text.
//!
//! The table is `data/provider_error_patterns.json` in this crate, embedded
//! with `include_str!`. It is JSON so the Ruby gem can load the same file with
//! its standard library; `data/provider_error_patterns.trongo` is the same
//! table as TrongoScript data, generated from the JSON and kept in sync by a
//! test. Rules are tried in order and the first match wins. Every rule carries
//! the provider messages it was written for (`examples`) and near misses it
//! must not catch (`counter_examples`), and the test suite checks both.
//!
//! [`classify_error`] is what a client uses on an error alone: the variant
//! decides when it is specific, and the table refines the generic ones.
//!
//! ```
//! use cosmos_llm::failure::{classify_error, classify_text, FailureCategory};
//! use cosmos_llm::CosmosError;
//!
//! // llama.cpp's context overflow arrives as an ordinary 400.
//! let err = CosmosError::InvalidRequest {
//!     provider: "openai".into(),
//!     message: "n_keep >= n_ctx, please increase the context size".into(),
//!     param: None,
//! };
//! let class = classify_error(&err);
//! assert_eq!(class.category, FailureCategory::ContextLength);
//! assert_eq!(class.rule.as_deref(), Some("context_length"));
//!
//! // A bare mention of quota is not an exhausted quota.
//! assert!(classify_text("checking quota").is_none());
//! ```

use std::sync::OnceLock;

use regex::{RegexSet, RegexSetBuilder};
use serde::{Deserialize, Serialize};

use crate::error::CosmosError;

/// The provider error pattern table, as shipped.
pub const PROVIDER_ERROR_PATTERNS_JSON: &str = include_str!("../data/provider_error_patterns.json");

/// What kind of failure ended a request or a run.
///
/// The request-level values line up one-to-one with [`CosmosError`] variants
/// ([`CosmosError::failure_category`]); the rest are run-level conditions
/// that no single response reports. On the wire each value is a `snake_case`
/// string (`"rate_limit"`), the same spelling the pattern table uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum FailureCategory {
    /// The prompt does not fit the model's context window.
    /// [`CosmosError::ContextLength`].
    ContextLength,
    /// The model does not exist or is not available to this account.
    /// [`CosmosError::ModelNotFound`].
    ModelNotFound,
    /// A safety system blocked the request or response.
    /// [`CosmosError::ContentFiltered`].
    ContentFiltered,
    /// The request was malformed. [`CosmosError::InvalidRequest`].
    InvalidRequest,
    /// The credentials were missing or rejected.
    /// [`CosmosError::Authentication`].
    Authentication,
    /// The account is out of credits or quota: waiting will not help.
    /// [`CosmosError::InsufficientQuota`].
    InsufficientQuota,
    /// The account is being throttled: waiting will help.
    /// [`CosmosError::RateLimit`].
    RateLimit,
    /// The provider is overloaded or failed (5xx). [`CosmosError::Server`].
    Server,
    /// The model answered with nothing.
    EmptyOutput,
    /// The request or stream took too long. [`CosmosError::Timeout`].
    Timeout,
    /// The provider could not be reached. [`CosmosError::Network`] and
    /// non-timeout [`CosmosError::Http`].
    Network,
    /// A tool failed in a way that ended the run.
    ToolError,
    /// Some other resource was not found. [`CosmosError::ResourceNotFound`].
    ResourceNotFound,
    /// The response could not be read. [`CosmosError::InvalidResponse`] and
    /// [`CosmosError::Json`].
    InvalidResponse,
    /// A stream broke in a way nothing more specific explains.
    /// [`CosmosError::Streaming`].
    Streaming,
    /// Local configuration is missing or wrong.
    /// [`CosmosError::Configuration`], [`CosmosError::UnsupportedProvider`] and
    /// [`CosmosError::EgressDenied`].
    Configuration,
    /// The caller cancelled. [`CosmosError::Cancelled`].
    Cancelled,
    /// An approver aborted the run.
    Aborted,
    /// The run hit its step cap or budget.
    LimitReached,
    /// The model's output broke an integrity rule, such as writing a
    /// `## user` line that would read as a real turn
    /// ([`crate::integrity::RoleSpoofGuard`]), and the run was stopped.
    OutputRejected,
    /// The run finished but did not deliver the output it declared: the
    /// file is missing, untouched, unreadable or the wrong type.
    OutputContract,
    /// A provider error that fits nothing more specific. [`CosmosError::Api`].
    Api,
    /// No evidence says what happened.
    Unknown,
}

impl FailureCategory {
    /// The `snake_case` name, as it appears on the wire and in the table.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ContextLength => "context_length",
            Self::ModelNotFound => "model_not_found",
            Self::ContentFiltered => "content_filtered",
            Self::InvalidRequest => "invalid_request",
            Self::Authentication => "authentication",
            Self::InsufficientQuota => "insufficient_quota",
            Self::RateLimit => "rate_limit",
            Self::Server => "server",
            Self::EmptyOutput => "empty_output",
            Self::Timeout => "timeout",
            Self::Network => "network",
            Self::ToolError => "tool_error",
            Self::ResourceNotFound => "resource_not_found",
            Self::InvalidResponse => "invalid_response",
            Self::Streaming => "streaming",
            Self::Configuration => "configuration",
            Self::Cancelled => "cancelled",
            Self::Aborted => "aborted",
            Self::LimitReached => "limit_reached",
            Self::OutputRejected => "output_rejected",
            Self::OutputContract => "output_contract",
            Self::Api => "api",
            Self::Unknown => "unknown",
        }
    }
}

impl std::fmt::Display for FailureCategory {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// One row of the pattern table.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ErrorPatternRule {
    /// Stable name for the rule, recorded in verdicts that used it.
    pub id: String,
    /// The category a match means.
    pub category: FailureCategory,
    /// Regular expressions, matched case-insensitively anywhere in the text.
    /// Any one matching is enough.
    pub patterns: Vec<String>,
    /// Regular expressions that veto the rule even when a pattern matched,
    /// so the text falls through to a later rule.
    #[serde(default)]
    pub unless: Vec<String>,
    /// Real provider messages that must classify to `category`.
    #[serde(default)]
    pub examples: Vec<String>,
    /// Messages that must not classify to `category`.
    #[serde(default)]
    pub counter_examples: Vec<String>,
}

/// The provider error pattern table: ordered rules, first match wins.
///
/// Plain data, so it loads from JSON or TrongoScript with no regex engine
/// involved. [`PatternMatcher`] compiles it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ErrorPatternTable {
    /// Bumped whenever a rule changes, so stored verdicts can be compared.
    pub version: u32,
    /// What the table is and how to read it.
    #[serde(default)]
    pub description: String,
    /// The rules, highest priority first.
    pub rules: Vec<ErrorPatternRule>,
}

impl ErrorPatternTable {
    /// Parses a table from its JSON form.
    ///
    /// # Errors
    ///
    /// [`CosmosError::Json`] if the text is not a table.
    pub fn from_json(text: &str) -> Result<Self, CosmosError> {
        Ok(serde_json::from_str(text)?)
    }

    /// The table this crate ships.
    pub fn builtin() -> &'static ErrorPatternTable {
        PatternMatcher::builtin().table()
    }
}

/// A compiled [`ErrorPatternTable`].
#[derive(Debug, Clone)]
pub struct PatternMatcher {
    table: ErrorPatternTable,
    compiled: Vec<(RegexSet, RegexSet)>,
}

fn compile(patterns: &[String]) -> Result<RegexSet, regex::Error> {
    RegexSetBuilder::new(patterns)
        .case_insensitive(true)
        .build()
}

impl PatternMatcher {
    /// Compiles every rule of `table`.
    ///
    /// # Errors
    ///
    /// [`CosmosError::Configuration`] naming the rule whose pattern does not
    /// compile.
    pub fn new(table: ErrorPatternTable) -> Result<Self, CosmosError> {
        let compiled = table
            .rules
            .iter()
            .map(|rule| {
                compile(&rule.patterns)
                    .and_then(|p| Ok((p, compile(&rule.unless)?)))
                    .map_err(|e| {
                        CosmosError::config(format!("error pattern rule {}: {e}", rule.id))
                    })
            })
            .collect::<Result<_, _>>()?;
        Ok(Self { table, compiled })
    }

    /// The matcher for the table this crate ships, compiled once.
    pub fn builtin() -> &'static PatternMatcher {
        static BUILTIN: OnceLock<PatternMatcher> = OnceLock::new();
        BUILTIN.get_or_init(|| {
            let table = ErrorPatternTable::from_json(PROVIDER_ERROR_PATTERNS_JSON)
                .expect("built-in error pattern table is valid JSON");
            PatternMatcher::new(table).expect("built-in error patterns compile")
        })
    }

    /// The table this matcher was built from.
    pub fn table(&self) -> &ErrorPatternTable {
        &self.table
    }

    /// The first rule that matches `text`, if any.
    pub fn classify(&self, text: &str) -> Option<&ErrorPatternRule> {
        self.table
            .rules
            .iter()
            .zip(&self.compiled)
            .find(|(_, (patterns, unless))| patterns.is_match(text) && !unless.is_match(text))
            .map(|(rule, _)| rule)
    }
}

/// Runs the built-in table over `text`.
///
/// # Examples
///
/// ```
/// use cosmos_llm::failure::{classify_text, FailureCategory};
///
/// let rule = classify_text("Your credit balance is too low to access the Anthropic API.").unwrap();
/// assert_eq!(rule.category, FailureCategory::InsufficientQuota);
/// ```
pub fn classify_text(text: &str) -> Option<&'static ErrorPatternRule> {
    PatternMatcher::builtin().classify(text)
}

/// What [`classify_error`] concluded about one error.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct ErrorClass {
    /// The category.
    pub category: FailureCategory,
    /// The pattern rule that decided it, when the variant alone did not.
    pub rule: Option<String>,
}

/// Classifies one error: the variant when it is specific, the pattern table
/// when the variant is generic.
///
/// A specific variant (`RateLimit`, `Authentication`, `ContextLength`, ...)
/// comes from a status code or a provider error type and is never overridden
/// by text. A generic one may be refined, but only towards categories it can
/// plausibly hide:
///
/// | Variant | May be refined to |
/// |---|---|
/// | `Api`, `Streaming` | anything in the table |
/// | `InvalidRequest` | `context_length`, `model_not_found`, `content_filtered`, `authentication`, `insufficient_quota` |
/// | `ResourceNotFound` | `model_not_found` |
/// | `Server` | `context_length` (local servers that 500 on overflow) |
///
/// A 400 that merely mentions a timeout parameter stays a bad request.
pub fn classify_error(err: &CosmosError) -> ErrorClass {
    let structured = err.failure_category();
    if let Some(rule) = refine(err, structured) {
        return ErrorClass {
            category: rule.category,
            rule: Some(rule.id.clone()),
        };
    }
    ErrorClass {
        category: structured,
        rule: None,
    }
}

fn refine(err: &CosmosError, structured: FailureCategory) -> Option<&'static ErrorPatternRule> {
    use FailureCategory as C;
    let allowed: fn(FailureCategory) -> bool = match err {
        CosmosError::Api { .. } | CosmosError::Streaming { .. } => |_| true,
        CosmosError::InvalidRequest { .. } => |c| {
            matches!(
                c,
                C::ContextLength
                    | C::ModelNotFound
                    | C::ContentFiltered
                    | C::Authentication
                    | C::InsufficientQuota
            )
        },
        CosmosError::ResourceNotFound { .. } => |c| c == C::ModelNotFound,
        CosmosError::Server { .. } => |c| c == C::ContextLength,
        _ => return None,
    };
    classify_text(&err.to_string())
        .filter(|rule| rule.category != structured && allowed(rule.category))
}

impl CosmosError {
    /// The category this variant stands for, from the variant alone.
    ///
    /// See [`classify_error`] for the version that also reads the message.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm::{failure::FailureCategory, CosmosError};
    ///
    /// let err = CosmosError::InsufficientQuota {
    ///     provider: "openai".into(),
    ///     message: "add credits".into(),
    /// };
    /// assert_eq!(err.failure_category(), FailureCategory::InsufficientQuota);
    /// ```
    pub fn failure_category(&self) -> FailureCategory {
        use FailureCategory as C;
        match self {
            Self::Api { .. } => C::Api,
            Self::RateLimit { .. } => C::RateLimit,
            Self::Authentication { .. } => C::Authentication,
            Self::InvalidRequest { .. } => C::InvalidRequest,
            Self::ResourceNotFound { .. } => C::ResourceNotFound,
            Self::Timeout { .. } => C::Timeout,
            Self::Server { .. } => C::Server,
            // The local egress policy refused the request: a configuration
            // decision, not a provider failure, and never retryable.
            Self::UnsupportedProvider { .. }
            | Self::Configuration { .. }
            | Self::EgressDenied { .. } => C::Configuration,
            Self::ModelNotFound { .. } => C::ModelNotFound,
            Self::InsufficientQuota { .. } => C::InsufficientQuota,
            Self::InvalidResponse { .. } | Self::Json(_) => C::InvalidResponse,
            Self::Network { source, .. } | Self::Http(source) if source.is_timeout() => C::Timeout,
            Self::Network { .. } | Self::Http(_) => C::Network,
            Self::Streaming { .. } => C::Streaming,
            Self::ContentFiltered { .. } => C::ContentFiltered,
            Self::ContextLength { .. } => C::ContextLength,
            Self::Cancelled => C::Cancelled,
        }
    }

    /// The variant's `snake_case` name (`"rate_limit"`), for logs and stored
    /// verdicts that should not depend on the message text.
    pub fn variant_name(&self) -> &'static str {
        match self {
            Self::Api { .. } => "api",
            Self::RateLimit { .. } => "rate_limit",
            Self::Authentication { .. } => "authentication",
            Self::InvalidRequest { .. } => "invalid_request",
            Self::ResourceNotFound { .. } => "resource_not_found",
            Self::Timeout { .. } => "timeout",
            Self::Server { .. } => "server",
            Self::UnsupportedProvider { .. } => "unsupported_provider",
            Self::Configuration { .. } => "configuration",
            Self::ModelNotFound { .. } => "model_not_found",
            Self::InsufficientQuota { .. } => "insufficient_quota",
            Self::InvalidResponse { .. } => "invalid_response",
            Self::Network { .. } => "network",
            Self::Streaming { .. } => "streaming",
            Self::ContentFiltered { .. } => "content_filtered",
            Self::ContextLength { .. } => "context_length",
            Self::Cancelled => "cancelled",
            Self::EgressDenied { .. } => "egress_denied",
            Self::Http(_) => "http",
            Self::Json(_) => "json",
        }
    }

    /// The HTTP status, when the error carries one.
    ///
    /// Only [`CosmosError::Server`] and [`CosmosError::Http`] record it; the
    /// other variants were derived from a status that the variant itself now
    /// stands for.
    pub fn http_status(&self) -> Option<u16> {
        match self {
            Self::Server { status, .. } => Some(*status),
            Self::Http(e) | Self::Network { source: e, .. } => e.status().map(|s| s.as_u16()),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn table() -> &'static ErrorPatternTable {
        ErrorPatternTable::builtin()
    }

    #[test]
    fn every_example_classifies_to_its_rule() {
        let mut wrong = Vec::new();
        for rule in &table().rules {
            assert!(!rule.examples.is_empty(), "{} has no examples", rule.id);
            for example in &rule.examples {
                let got = classify_text(example).map(|r| r.id.as_str());
                if got != Some(rule.id.as_str()) {
                    wrong.push(format!("{example:?}: want {}, got {got:?}", rule.id));
                }
            }
        }
        assert!(wrong.is_empty(), "{}", wrong.join("\n"));
    }

    #[test]
    fn no_counter_example_classifies_to_its_rule() {
        for rule in &table().rules {
            for counter in &rule.counter_examples {
                let got = classify_text(counter).map(|r| r.category);
                assert_ne!(got, Some(rule.category), "{counter:?} matched {}", rule.id);
            }
        }
    }

    #[test]
    fn checking_quota_is_not_hard_quota() {
        assert!(classify_text("checking quota").is_none());
        assert_ne!(
            classify_text("checking quota before the request: 429 Too Many Requests")
                .map(|r| r.category),
            Some(FailureCategory::InsufficientQuota)
        );
    }

    #[test]
    fn rule_ids_are_unique() {
        let mut ids: Vec<_> = table().rules.iter().map(|r| r.id.as_str()).collect();
        ids.sort_unstable();
        ids.dedup();
        assert_eq!(ids.len(), table().rules.len());
    }

    #[test]
    fn priority_follows_the_spec() {
        use FailureCategory as C;
        let order: Vec<_> = table().rules.iter().map(|r| r.category).collect();
        let pos = |c| order.iter().position(|x| *x == c).unwrap();
        let chain = [
            C::ContextLength,
            C::ModelNotFound,
            C::InvalidRequest,
            C::Authentication,
            C::InsufficientQuota,
            C::RateLimit,
            C::EmptyOutput,
            C::Timeout,
            C::ToolError,
        ];
        for pair in chain.windows(2) {
            assert!(
                pos(pair[0]) < pos(pair[1]),
                "{} before {}",
                pair[0],
                pair[1]
            );
        }
    }

    #[test]
    fn category_names_match_serde() {
        for rule in &table().rules {
            let wire = serde_json::to_value(rule.category).unwrap();
            assert_eq!(wire, rule.category.as_str());
        }
    }

    #[test]
    fn specific_variants_are_not_overridden_by_text() {
        let err = CosmosError::RateLimit {
            provider: "openai".into(),
            message: "prompt is too long".into(),
            retry_after: None,
        };
        let class = classify_error(&err);
        assert_eq!(class.category, FailureCategory::RateLimit);
        assert_eq!(class.rule, None);
    }

    #[test]
    fn generic_variants_are_refined_only_within_reason() {
        let ctx = CosmosError::InvalidRequest {
            provider: "openai".into(),
            message: "prefill context too large".into(),
            param: None,
        };
        assert_eq!(
            classify_error(&ctx).category,
            FailureCategory::ContextLength
        );

        // A 400 about a timeout parameter is still a bad request.
        let param = CosmosError::InvalidRequest {
            provider: "openai".into(),
            message: "timeout must be positive".into(),
            param: Some("timeout".into()),
        };
        assert_eq!(
            classify_error(&param).category,
            FailureCategory::InvalidRequest
        );

        let api = CosmosError::Api {
            provider: "openrouter".into(),
            message: "unexpected status 418: Insufficient credits".into(),
        };
        let class = classify_error(&api);
        assert_eq!(class.category, FailureCategory::InsufficientQuota);
        assert_eq!(class.rule.as_deref(), Some("insufficient_quota"));
    }

    #[test]
    fn a_bad_rule_names_itself() {
        let mut table = table().clone();
        table.rules[0].patterns.push("(".into());
        let err = PatternMatcher::new(table).unwrap_err().to_string();
        assert!(err.contains("context_length"), "{err}");
    }
}
