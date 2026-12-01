use std::error::Error as StdError;

use thiserror::Error;

use cosmos_llm_adapter::AdapterError;
use cosmos_llm_cache::CacheError;
use cosmos_llm_signature::SignatureError;

/// A boxed error from a [`LanguageModel`](crate::LanguageModel)
/// implementation.
pub type BoxError = Box<dyn StdError + Send + Sync>;

/// Errors produced while running a predictor.
#[derive(Debug, Error)]
#[non_exhaustive]
pub enum PredictError {
    /// The inputs did not fit the signature.
    #[error(transparent)]
    Signature(#[from] SignatureError),

    /// The adapter could not render the prompt.
    #[error(transparent)]
    Adapter(AdapterError),

    /// The model's reply could not be parsed, even after correction turns.
    #[error("could not parse the model's reply after {attempts} attempt(s): {message}")]
    Parse {
        /// The adapter's complaint about the last reply.
        message: String,
        /// The last reply, verbatim.
        completion: String,
        /// How many replies were tried.
        attempts: usize,
    },

    /// The reply was cut off by the output token limit.
    ///
    /// Not retried as a parse failure and never cached: asking again with the
    /// same limit would cut it off again. Raise `max_tokens` instead.
    #[error("the model's reply was cut off at the token limit ({})", limit_text(*.max_tokens))]
    Truncated {
        /// The `max_tokens` the request set, or `None` when it left the limit
        /// to the provider's default.
        max_tokens: Option<u32>,
        /// The partial reply, verbatim.
        completion: String,
    },

    /// The provider withheld the reply or the model declined to give one,
    /// e.g. a content filter or an explicit refusal.
    ///
    /// Not retried as a parse failure and never cached.
    #[error("the model refused to answer (finish_reason '{reason}')")]
    Refused {
        /// The finish reason the provider reported, verbatim.
        reason: String,
    },

    /// The language model failed.
    #[error("language model error: {0}")]
    Model(#[source] BoxError),

    /// The cache failed. Reads that fail are treated as misses by the
    /// built-in stores; this is raised only for a store that reports one.
    #[error(transparent)]
    Cache(#[from] CacheError),

    /// The predictor was configured inconsistently.
    #[error("{0}")]
    Config(String),

    /// A named strategy or backend was not found.
    #[error(transparent)]
    NotFound(#[from] cosmos_llm_registry::NotFound),

    /// No attempt of a sampling module produced a prediction.
    #[error("all {attempts} attempt(s) failed; last error: {last}")]
    AllAttemptsFailed {
        /// How many attempts were made.
        attempts: usize,
        /// The final attempt's error.
        last: Box<PredictError>,
    },

    /// A critique loop ended with no draft to return: no round shipped and
    /// the panel's fallback is `fail`.
    #[error("the critique did not converge after {rounds} round(s); {}", best_text(*.best))]
    NotConverged {
        /// How many rounds were closed.
        rounds: usize,
        /// The highest composite any round reached.
        best: Option<f64>,
    },
}

fn best_text(best: Option<f64>) -> String {
    match best {
        Some(score) => format!("best composite {score}"),
        None => "no round was scored".to_owned(),
    }
}

fn limit_text(max_tokens: Option<u32>) -> String {
    match max_tokens {
        Some(n) => format!("max_tokens {n}"),
        None => "provider default".to_owned(),
    }
}

impl From<AdapterError> for PredictError {
    fn from(error: AdapterError) -> Self {
        match error {
            AdapterError::Signature(inner) => Self::Signature(inner),
            AdapterError::NotFound(inner) => Self::NotFound(inner),
            other => Self::Adapter(other),
        }
    }
}

#[cfg(feature = "client")]
impl From<cosmos_llm::CosmosError> for PredictError {
    fn from(error: cosmos_llm::CosmosError) -> Self {
        Self::Model(Box::new(error))
    }
}

/// A model error that says whether it is worth retrying.
///
/// [`PredictError::Model`] holds any error, and predict cannot downcast to a
/// type it does not know. A [`LanguageModel`](crate::LanguageModel) that is
/// not `cosmos_llm::Client` (an installed agent CLI, a local model) wraps
/// its error in this to keep its classification readable through
/// [`PredictError::is_retryable`].
///
/// # Examples
///
/// ```
/// use std::time::Duration;
/// use cosmos_llm_predict::{ClassifiedError, PredictError};
///
/// let err = PredictError::Model(Box::new(ClassifiedError::permanent("usage limit reached")));
/// assert!(!err.is_retryable());
///
/// let err = PredictError::Model(Box::new(
///     ClassifiedError::transient("crashed").retry_after(Duration::from_secs(3)),
/// ));
/// assert!(err.is_retryable());
/// assert_eq!(err.retry_after(), Some(Duration::from_secs(3)));
/// ```
#[derive(Debug)]
pub struct ClassifiedError {
    /// Whether running the same call again could succeed.
    pub retryable: bool,
    /// A delay the failing party asked for.
    pub retry_after: Option<std::time::Duration>,
    /// The error itself.
    pub error: BoxError,
}

impl ClassifiedError {
    /// Wraps `error` with a classification.
    pub fn new(error: impl Into<BoxError>, retryable: bool) -> Self {
        Self {
            retryable,
            retry_after: None,
            error: error.into(),
        }
    }

    /// An error that retrying will not fix.
    pub fn permanent(error: impl Into<BoxError>) -> Self {
        Self::new(error, false)
    }

    /// An error that retrying may fix.
    pub fn transient(error: impl Into<BoxError>) -> Self {
        Self::new(error, true)
    }

    /// Sets the delay to wait before retrying.
    #[must_use]
    pub fn retry_after(mut self, delay: std::time::Duration) -> Self {
        self.retry_after = Some(delay);
        self
    }
}

impl std::fmt::Display for ClassifiedError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.error.fmt(f)
    }
}

impl StdError for ClassifiedError {
    fn source(&self) -> Option<&(dyn StdError + 'static)> {
        self.error.source()
    }
}

/// What the first classified error in a model error's source chain says.
fn classify(error: &(dyn StdError + 'static)) -> Option<(bool, Option<std::time::Duration>)> {
    let mut next: Option<&(dyn StdError + 'static)> = Some(error);
    while let Some(e) = next {
        if let Some(c) = e.downcast_ref::<ClassifiedError>() {
            return Some((c.retryable, c.retry_after));
        }
        #[cfg(feature = "client")]
        if let Some(c) = e.downcast_ref::<cosmos_llm::CosmosError>() {
            return Some((c.is_retryable(), c.retry_after()));
        }
        next = e.source();
    }
    None
}

impl PredictError {
    /// Whether running the same call again could succeed.
    ///
    /// - [`Model`](Self::Model) defers to the first `cosmos_llm::CosmosError`
    ///   or [`ClassifiedError`] in its source chain, so an exhausted quota,
    ///   bad credentials or an unknown model are not retried. A model error
    ///   with neither is assumed transient.
    /// - [`Parse`](Self::Parse) is retryable: the reply was malformed, and
    ///   another sample may not be.
    /// - [`AllAttemptsFailed`](Self::AllAttemptsFailed) asks its last error.
    /// - [`Truncated`](Self::Truncated) and [`Refused`](Self::Refused) are
    ///   not: the same request gets the same answer. Neither are
    ///   configuration, signature, adapter or lookup errors.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm_predict::PredictError;
    ///
    /// assert!(PredictError::Model("connection reset".into()).is_retryable());
    /// assert!(!PredictError::Config("no model".into()).is_retryable());
    /// ```
    pub fn is_retryable(&self) -> bool {
        match self {
            Self::Model(e) => classify(e.as_ref()).map_or(true, |(r, _)| r),
            Self::Parse { .. } | Self::Cache(_) => true,
            Self::AllAttemptsFailed { last, .. } => last.is_retryable(),
            Self::Signature(_)
            | Self::Adapter(_)
            | Self::Truncated { .. }
            | Self::Refused { .. }
            | Self::Config(_)
            | Self::NotFound(_)
            | Self::NotConverged { .. } => false,
        }
    }

    /// A delay the failing party asked for before a retry (an HTTP
    /// `Retry-After`), found the same way as [`is_retryable`](Self::is_retryable).
    pub fn retry_after(&self) -> Option<std::time::Duration> {
        match self {
            Self::Model(e) => classify(e.as_ref()).and_then(|(_, d)| d),
            Self::AllAttemptsFailed { last, .. } => last.retry_after(),
            _ => None,
        }
    }
}

impl retry_policy::Retryable for PredictError {
    fn is_retryable(&self) -> bool {
        PredictError::is_retryable(self)
    }

    fn retry_after(&self) -> Option<std::time::Duration> {
        PredictError::retry_after(self)
    }
}

#[cfg(test)]
mod retry_tests {
    use super::*;

    #[cfg(feature = "client")]
    #[test]
    fn the_clients_classification_survives() {
        use cosmos_llm::CosmosError;
        use std::time::Duration;

        let quota = PredictError::from(CosmosError::InsufficientQuota {
            provider: "openrouter".into(),
            message: "Insufficient credits".into(),
        });
        assert!(!quota.is_retryable());

        let limited = PredictError::from(CosmosError::RateLimit {
            provider: "openai".into(),
            message: "slow down".into(),
            retry_after: Some(Duration::from_secs(7)),
        });
        assert!(limited.is_retryable());
        assert_eq!(limited.retry_after(), Some(Duration::from_secs(7)));

        let wrapped = PredictError::AllAttemptsFailed {
            attempts: 2,
            last: Box::new(quota),
        };
        assert!(!wrapped.is_retryable());
    }

    #[test]
    fn unknown_model_errors_are_transient() {
        let e = PredictError::Model("boom".into());
        assert!(e.is_retryable());
        assert_eq!(e.retry_after(), None);
    }

    #[test]
    fn a_classified_error_is_found_through_a_wrapper() {
        #[derive(Debug)]
        struct Outer(ClassifiedError);
        impl std::fmt::Display for Outer {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                write!(f, "outer: {}", self.0)
            }
        }
        impl StdError for Outer {
            fn source(&self) -> Option<&(dyn StdError + 'static)> {
                Some(&self.0)
            }
        }
        let e = PredictError::Model(Box::new(Outer(ClassifiedError::permanent("not logged in"))));
        assert!(!e.is_retryable());
    }

    #[test]
    fn output_problems_and_settings_problems() {
        let parse = PredictError::Parse {
            message: "no json".into(),
            completion: String::new(),
            attempts: 2,
        };
        assert!(parse.is_retryable());
        let cut = PredictError::Truncated {
            max_tokens: Some(10),
            completion: String::new(),
        };
        assert!(!cut.is_retryable());
        assert!(!PredictError::Refused {
            reason: "content_filter".into()
        }
        .is_retryable());
    }
}
