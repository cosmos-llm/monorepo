use std::sync::Arc;

use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use cosmos_llm_adapter::{Adapter, AdapterError, ChatAdapter, Message};
use cosmos_llm_cache::CacheStore;
use cosmos_llm_example::Example;
use cosmos_llm_signature::{Field, Signature};

use crate::error::PredictError;
use crate::model::{CallOptions, Completion, LanguageModel, Usage};
use crate::module::Module;
use crate::prediction::Prediction;

/// The adapter a predictor uses unless told otherwise, resolved through the
/// adapter registry so that an application's own `chat` adapter takes effect.
pub const DEFAULT_ADAPTER: &str = "chat";

/// The output field [`Predict::chain_of_thought`] adds.
pub const REASONING_FIELD: &str = "reasoning";

/// The description given to the reasoning field.
pub const REASONING_DESC: &str =
    "Think step by step. Work through the problem before giving the other fields.";

/// How many times a reply that fails to parse is retried by default.
pub const DEFAULT_MAX_PARSE_RETRIES: usize = 1;

/// A call as [`Predict`] would make it, without making it.
///
/// Enough to show the request, to look a reply up, or to have something
/// other than the model answer it: a person, or an agent working on its own
/// time. Hand their answer to [`Predict::accept`] or
/// [`Predict::accept_reply`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Prepared {
    /// The conversation the model would be sent first.
    pub messages: Vec<Message>,
    /// The options it would be sent with, adapter parameters included.
    pub options: CallOptions,
    /// The key the first reply is cached under. It covers everything that
    /// shapes the request: signature, backend, model, messages, options.
    pub request_key: String,
    /// A digest of the coerced input values and nothing else.
    ///
    /// Unchanged by the model, the options, the adapter or the instructions.
    /// Store it beside an answer to tell later whether the answer was given
    /// to the inputs as they are now.
    pub inputs_key: String,
}

/// One LLM call, described by a signature.
///
/// This is where the pieces meet: the [`Adapter`] renders the signature and
/// inputs into messages, the [`LanguageModel`] answers them, and the adapter
/// parses the reply back into typed values. Each collaborator is a trait
/// object, so any of them can be replaced without touching the others.
///
/// When a reply cannot be parsed, the predictor shows the model its own
/// reply and the parse error and asks again. Models usually fix a format
/// mistake once shown it, and one extra call is cheaper than a failed run.
///
/// # Examples
///
/// ```
/// # #[cfg(feature = "client")] {
/// use std::sync::Arc;
/// use cosmos_llm::{providers::mock::MockProvider, Client};
/// use cosmos_llm_predict::Predict;
/// use cosmos_llm_signature::Signature;
/// use serde_json::json;
///
/// # tokio_test::block_on(async {
/// let model = Client::from_provider(Box::new(
///     MockProvider::new().respond("[[ ## answer ## ]]\n4\n\n[[ ## done ## ]]"),
/// ))
/// .with_model("mock");
///
/// let predict = Predict::new(Signature::parse("question -> answer: int").unwrap(), Arc::new(model));
/// let prediction = predict.call(&json!({ "question": "What is 2+2?" })).await.unwrap();
/// assert_eq!(prediction.values["answer"], 4);
/// # })
/// # }
/// ```
#[derive(Clone)]
pub struct Predict {
    signature: Signature,
    model: Arc<dyn LanguageModel>,
    adapter: Arc<dyn Adapter>,
    cache: Option<Arc<dyn CacheStore>>,
    demos: Vec<Example>,
    options: CallOptions,
    max_parse_retries: usize,
}

impl Predict {
    /// A predictor for `signature`, answered by `model`, using the default
    /// adapter, no cache, and no demonstrations.
    pub fn new(signature: Signature, model: Arc<dyn LanguageModel>) -> Self {
        // The built-in is always registered, so the fallback only matters if a
        // plugin's constructor is broken; a predictor is still better than none.
        let adapter: Arc<dyn Adapter> = match cosmos_llm_adapter::adapter(DEFAULT_ADAPTER) {
            Ok(adapter) => Arc::from(adapter),
            Err(_) => Arc::new(ChatAdapter),
        };
        Self {
            signature,
            model,
            adapter,
            cache: None,
            demos: Vec::new(),
            options: CallOptions::default(),
            max_parse_retries: DEFAULT_MAX_PARSE_RETRIES,
        }
    }

    /// A predictor that asks the model to reason before answering.
    ///
    /// Adds a [`REASONING_FIELD`] output ahead of the declared outputs.
    /// Adapters render outputs in order, so the model writes its reasoning
    /// first and its answer after — that ordering is the whole mechanism. The
    /// reasoning stays on the prediction for logging or for a metric that
    /// cares how an answer was reached.
    ///
    /// # Errors
    ///
    /// Returns [`PredictError::Signature`] when the signature already has a
    /// field named `reasoning`.
    pub fn chain_of_thought(
        signature: Signature,
        model: Arc<dyn LanguageModel>,
    ) -> Result<Self, PredictError> {
        let reasoning = Field::output(REASONING_FIELD).desc(REASONING_DESC);
        Ok(Self::new(signature.with_leading_output(reasoning)?, model))
    }

    /// Replaces the adapter.
    #[must_use]
    pub fn adapter(mut self, adapter: Arc<dyn Adapter>) -> Self {
        self.adapter = adapter;
        self
    }

    /// Caches replies in `cache`, keyed by everything that shapes the request.
    #[must_use]
    pub fn cache(mut self, cache: Arc<dyn CacheStore>) -> Self {
        self.cache = Some(cache);
        self
    }

    /// Sets the demonstrations rendered ahead of each call.
    #[must_use]
    pub fn demos(mut self, demos: Vec<Example>) -> Self {
        self.demos = demos;
        self
    }

    /// Sets the default call options; per-call options are layered over them.
    #[must_use]
    pub fn options(mut self, options: CallOptions) -> Self {
        self.options = options;
        self
    }

    /// Sets how many times an unparseable reply is retried with a correction
    /// turn. Zero disables retries.
    #[must_use]
    pub fn max_parse_retries(mut self, retries: usize) -> Self {
        self.max_parse_retries = retries;
        self
    }

    /// A copy with different instructions, leaving this predictor untouched.
    #[must_use]
    pub fn with_instructions(&self, text: impl Into<String>) -> Self {
        let mut copy = self.clone();
        copy.signature = self.signature.with_instructions(text);
        copy
    }

    /// The signature, including any field this predictor added.
    pub fn signature(&self) -> &Signature {
        &self.signature
    }

    /// The demonstrations.
    pub fn demo_examples(&self) -> &[Example] {
        &self.demos
    }

    /// Runs the predictor on a JSON object of inputs with default options.
    ///
    /// # Errors
    ///
    /// As for [`Module::forward`].
    pub async fn call(&self, inputs: &Value) -> Result<Prediction, PredictError> {
        self.forward(object(inputs)?, &CallOptions::default()).await
    }

    /// The request [`call`](Self::call) would send first, without sending it.
    ///
    /// # Errors
    ///
    /// [`PredictError::Config`] when `inputs` is not a JSON object,
    /// [`PredictError::Signature`] when it does not fit the signature, and
    /// [`PredictError::Adapter`] when the prompt cannot be rendered.
    ///
    /// # Examples
    ///
    /// ```
    /// # #[cfg(feature = "client")] {
    /// # use std::sync::Arc;
    /// # use cosmos_llm::{providers::mock::MockProvider, Client};
    /// use cosmos_llm_predict::Predict;
    /// use cosmos_llm_signature::Signature;
    /// use serde_json::json;
    ///
    /// # let model = Client::from_provider(Box::new(MockProvider::new()));
    /// let predict = Predict::new(Signature::parse("question -> answer: int").unwrap(), Arc::new(model));
    /// let prepared = predict.prepare(&json!({ "question": "What is 2+2?" })).unwrap();
    /// assert!(prepared.messages.last().unwrap().content.contains("2+2"));
    ///
    /// // Someone reads that and answers; the signature still has the last word.
    /// assert_eq!(predict.accept(&json!({ "answer": "4" })).unwrap().values["answer"], 4);
    /// assert!(predict.accept(&json!({ "answer": "four" })).is_err());
    /// # }
    /// ```
    pub fn prepare(&self, inputs: &Value) -> Result<Prepared, PredictError> {
        self.prepare_with(object(inputs)?, &CallOptions::default())
    }

    /// As [`prepare`](Self::prepare), for [`Module::forward`]'s arguments.
    ///
    /// # Errors
    ///
    /// As for [`prepare`](Self::prepare).
    pub fn prepare_with(
        &self,
        inputs: &Map<String, Value>,
        options: &CallOptions,
    ) -> Result<Prepared, PredictError> {
        let (inputs, messages, options) = self.request(inputs, options)?;
        Ok(Prepared {
            request_key: self.key(&messages, &options),
            inputs_key: cosmos_llm_cache::key_for(&Value::Object(inputs)),
            messages,
            options,
        })
    }

    /// A prediction from output values the model did not produce.
    ///
    /// The values are coerced as a parsed reply's are: undeclared keys are
    /// dropped, defaults filled in, and a missing or ill-typed field is an
    /// error. Nothing is asked and nothing is cached, so `usage` is `None`
    /// and `attempts` is 0. `completion` is the coerced values as JSON.
    ///
    /// # Errors
    ///
    /// [`PredictError::Config`] when `values` is not a JSON object, and
    /// [`PredictError::Signature`] when it does not fit the signature.
    pub fn accept(&self, values: &Value) -> Result<Prediction, PredictError> {
        object(values)?;
        let values = self.signature.coerce_outputs(values)?;
        let completion = Value::Object(values.clone()).to_string();
        Ok(accepted(values, completion))
    }

    /// As [`accept`](Self::accept), from text in the format the prompt asks
    /// for, read by this predictor's adapter.
    ///
    /// # Errors
    ///
    /// [`PredictError::Parse`] when the text does not parse. There is no
    /// correction turn; the message says what to fix.
    pub fn accept_reply(&self, text: &str) -> Result<Prediction, PredictError> {
        match self.adapter.parse(&self.signature, text) {
            Ok(values) => Ok(accepted(values, text.to_owned())),
            Err(AdapterError::Parse { message, .. }) => Err(PredictError::Parse {
                message,
                completion: text.to_owned(),
                attempts: 1,
            }),
            Err(other) => Err(other.into()),
        }
    }

    /// The tunable state — instructions and demonstrations — as JSON, for
    /// saving an optimized predictor.
    pub fn dump_state(&self) -> Value {
        let instructions = self
            .signature
            .has_instructions()
            .then(|| self.signature.instructions());
        json!({ "instructions": instructions, "demos": self.demos })
    }

    /// Restores state produced by [`Predict::dump_state`].
    ///
    /// # Errors
    ///
    /// Returns [`PredictError::Config`] when the state is not shaped as
    /// `dump_state` writes it.
    pub fn load_state(&mut self, state: &Value) -> Result<(), PredictError> {
        if let Some(text) = state.get("instructions").and_then(Value::as_str) {
            self.signature = self.signature.with_instructions(text);
        }
        if let Some(demos) = state.get("demos") {
            self.demos = serde_json::from_value(demos.clone()).map_err(|e| {
                PredictError::Config(format!("invalid demos in predictor state: {e}"))
            })?;
        }
        Ok(())
    }

    /// The coerced inputs, and the messages and options of the first attempt.
    #[allow(clippy::type_complexity)]
    fn request(
        &self,
        inputs: &Map<String, Value>,
        options: &CallOptions,
    ) -> Result<(Map<String, Value>, Vec<Message>, CallOptions), PredictError> {
        let sig = &self.signature;
        let inputs = sig.coerce_inputs(&Value::Object(inputs.clone()))?;
        let demos: Vec<Map<String, Value>> = self
            .demos
            .iter()
            .map(|demo| demo.values().clone())
            .collect();
        let messages = self.adapter.format(sig, &inputs, &demos)?;

        let mut options = options.over(&self.options);
        // Adapter parameters fill gaps; an explicit option for the same key
        // wins, since the caller asked for it by name.
        for (key, value) in self.adapter.request_params(sig)? {
            options.extra.entry(key).or_insert(value);
        }
        Ok((inputs, messages, options))
    }

    /// The cache key of one attempt.
    fn key(&self, messages: &[Message], options: &CallOptions) -> String {
        cosmos_llm_cache::key_for(&json!({
            "signature": self.signature.cache_key(),
            "model": self.model.identity_for(options),
            "messages": messages,
            "options": options,
        }))
    }

    async fn run(
        &self,
        inputs: &Map<String, Value>,
        options: &CallOptions,
    ) -> Result<Prediction, PredictError> {
        let sig = &self.signature;
        let (_, mut messages, options) = self.request(inputs, options)?;

        let allowed = self.max_parse_retries + 1;
        let mut usage: Option<Usage> = None;
        for attempt in 1..=allowed {
            let (completion, cached) = self.complete(&messages, &options).await?;
            if let Some(spent) = completion.usage.as_ref().filter(|_| !cached) {
                usage = Some(usage.map_or_else(|| spent.clone(), |total| total.plus(spent)));
            }
            match self.adapter.parse(sig, &completion.text) {
                Ok(values) => {
                    return Ok(Prediction {
                        values,
                        completion: completion.text,
                        usage,
                        cached,
                        attempts: attempt,
                        finish_reason: completion.finish_reason,
                        meta: Map::new(),
                    })
                }
                Err(AdapterError::Parse { message, .. }) => {
                    if attempt == allowed {
                        return Err(PredictError::Parse {
                            message,
                            completion: completion.text,
                            attempts: attempt,
                        });
                    }
                    messages.push(Message::assistant(completion.text));
                    messages.push(Message::user(format!(
                        "That response could not be parsed: {message}\n\n\
                         Reply again with the same content in the required format. \
                         Output only the formatted fields."
                    )));
                }
                Err(other) => return Err(other.into()),
            }
        }
        unreachable!("the loop runs at least once and returns on its last attempt")
    }

    /// Sends the messages, through the cache when one is set.
    ///
    /// Returns the completion and whether it was a cache hit. Only a
    /// completion is ever written: a model error — including a truncated or
    /// refused reply — returns before the write, so a rerun asks again
    /// rather than replaying it. An entry that
    /// does not decode is treated as a miss and overwritten, and a failed
    /// write is ignored: losing a cache entry costs a future call, but losing
    /// the completion in hand costs this one.
    async fn complete(
        &self,
        messages: &[Message],
        options: &CallOptions,
    ) -> Result<(Completion, bool), PredictError> {
        let Some(cache) = &self.cache else {
            return Ok((self.model.complete(messages, options).await?, false));
        };
        let key = self.key(messages, options);
        if let Some(hit) = cache.get(&key)? {
            if let Ok(completion) = serde_json::from_value::<Completion>(hit) {
                return Ok((completion, true));
            }
        }
        let completion = self.model.complete(messages, options).await?;
        if let Ok(value) = serde_json::to_value(&completion) {
            let _ = cache.put(&key, &value);
        }
        Ok((completion, false))
    }
}

fn object(value: &Value) -> Result<&Map<String, Value>, PredictError> {
    value.as_object().ok_or_else(|| {
        PredictError::Config(format!("expected a JSON object of values, got {value}"))
    })
}

fn accepted(values: Map<String, Value>, completion: String) -> Prediction {
    Prediction {
        values,
        completion,
        usage: None,
        cached: false,
        attempts: 0,
        finish_reason: None,
        meta: Map::new(),
    }
}

impl Module for Predict {
    fn forward<'a>(
        &'a self,
        inputs: &'a Map<String, Value>,
        options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Prediction, PredictError>> {
        Box::pin(self.run(inputs, options))
    }
}

impl std::fmt::Debug for Predict {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Predict")
            .field("signature", &self.signature.to_string())
            .field("model", &self.model.identity())
            .field("demos", &self.demos.len())
            .field("cached", &self.cache.is_some())
            .finish_non_exhaustive()
    }
}
