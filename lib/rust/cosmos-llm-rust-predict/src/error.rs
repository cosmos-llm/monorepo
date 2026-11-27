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
