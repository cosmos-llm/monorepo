use std::sync::Arc;

use futures_util::future::BoxFuture;
use serde_json::{json, Map, Value};

use cosmos_llm_evaluate::lint::{self, Finding, Linter, Severity};
use cosmos_llm_signature::{Field, Signature};

use crate::error::PredictError;
use crate::model::{CallOptions, Usage};
use crate::module::Module;
use crate::prediction::Prediction;

/// How many times [`Refine`] calls its module unless told otherwise: the
/// first draft and one repair.
pub const DEFAULT_REFINE_ROUNDS: usize = 2;

/// The input field [`Refine`] puts the repair prompt in.
pub const FEEDBACK_FIELD: &str = "feedback";

/// The input field [`Refine`] puts the previous draft in.
pub const DRAFT_FIELD: &str = "draft";

/// `signature` with optional [`FEEDBACK_FIELD`] and [`DRAFT_FIELD`]
/// inputs, so a predictor built on it sees the repair prompt.
///
/// # Errors
///
/// Returns [`PredictError::Signature`] when the signature already has a
/// field by either name.
pub fn repair_inputs(signature: &Signature) -> Result<Signature, PredictError> {
    Ok(signature
        .to_builder()
        .field(
            Field::input(DRAFT_FIELD)
                .optional()
                .desc("Your previous attempt, which had problems. Empty on a first attempt."),
        )
        .field(
            Field::input(FEEDBACK_FIELD)
                .optional()
                .desc("What was wrong with the previous attempt, and how to fix it."),
        )
        .build()?)
}

/// Re-runs a module with lint findings as feedback until no P0 finding is
/// left.
///
/// Each round lints one output field with a
/// [`Linter`](cosmos_llm_evaluate::lint::Linter). A clean round (no P0
/// findings) ends the loop. Otherwise the findings are rendered by
/// [`repair_message`](cosmos_llm_evaluate::lint::repair_message) and the
/// module is called again with two extra inputs: the prompt under
/// [`FEEDBACK_FIELD`] and the rejected text under [`DRAFT_FIELD`]. The
/// wrapped module only sees them if its signature declares them; see
/// [`repair_inputs`].
///
/// Unlike a judge panel, a round costs one call and no judge, so this is
/// the cheap first line of defence against filler, placeholders and
/// invented numbers.
///
/// When the rounds run out, the best round is returned: fewest P0 findings,
/// then lowest weighted penalty, the later round on a tie. A round whose
/// call fails after an earlier round succeeded ends the loop with what is in
/// hand; a failing first round is an error.
///
/// The returned [`Prediction::meta`] gains `refine_rounds` (calls made),
/// `refine_clean` (no P0 finding left), and `refine_findings` (what is left,
/// as JSON); `refine_error` when a later round failed. Usage is the total
/// across rounds.
///
/// # Examples
///
/// ```
/// # #[cfg(feature = "client")] {
/// use std::sync::Arc;
/// use cosmos_llm::{providers::mock::MockProvider, Client};
/// use cosmos_llm_evaluate::lint::Linter;
/// use cosmos_llm_predict::{repair_inputs, CallOptions, Module, Predict, Refine};
/// use cosmos_llm_signature::Signature;
///
/// # tokio_test::block_on(async {
/// let model = Client::from_provider(Box::new(
///     MockProvider::new()
///         .respond("[[ ## copy ## ]]\nShips 10× faster. TODO: quote\n\n[[ ## done ## ]]")
///         .respond("[[ ## copy ## ]]\nShips in one command.\n\n[[ ## done ## ]]"),
/// ))
/// .with_model("mock");
///
/// let sig = repair_inputs(&Signature::parse("brief -> copy").unwrap()).unwrap();
/// let refine = Refine::new(Predict::new(sig, Arc::new(model)), Arc::new(Linter::default_pack()), "copy");
///
/// let inputs = serde_json::json!({ "brief": "a CLI tool" });
/// let prediction = refine.forward(inputs.as_object().unwrap(), &CallOptions::default()).await.unwrap();
/// assert_eq!(prediction.values["copy"], "Ships in one command.");
/// assert_eq!(prediction.meta["refine_rounds"], 2);
/// assert_eq!(prediction.meta["refine_clean"], true);
/// # })
/// # }
/// ```
pub struct Refine<M> {
    module: M,
    linter: Arc<Linter>,
    field: String,
    target: String,
    max_rounds: usize,
}

impl<M: Module> Refine<M> {
    /// Refines `module`'s `field` output against `linter`, for up to
    /// [`DEFAULT_REFINE_ROUNDS`] calls.
    pub fn new(module: M, linter: Arc<Linter>, field: impl Into<String>) -> Self {
        let field = field.into();
        Self {
            module,
            linter,
            target: field.clone(),
            field,
            max_rounds: DEFAULT_REFINE_ROUNDS,
        }
    }

    /// Sets how many calls may be made in all, the first included.
    ///
    /// # Errors
    ///
    /// Returns [`PredictError::Config`] when `rounds` is zero.
    pub fn max_rounds(mut self, rounds: usize) -> Result<Self, PredictError> {
        if rounds == 0 {
            return Err(PredictError::Config(
                "Refine needs at least one round".to_owned(),
            ));
        }
        self.max_rounds = rounds;
        Ok(self)
    }

    /// Names what the repair prompt asks the model to re-emit. Defaults to
    /// the field name.
    #[must_use]
    pub fn target(mut self, target: impl Into<String>) -> Self {
        self.target = target.into();
        self
    }

    /// The wrapped module.
    pub fn inner(&self) -> &M {
        &self.module
    }

    async fn run(
        &self,
        inputs: &Map<String, Value>,
        options: &CallOptions,
    ) -> Result<Prediction, PredictError> {
        // (P0 count, weighted penalty, prediction, its findings)
        let mut best: Option<(usize, f64, Prediction, Vec<Finding>)> = None;
        let mut repair: Option<(String, String)> = None;
        let mut total: Option<Usage> = None;
        let mut rounds = 0;
        let mut late_error = None;

        for _ in 0..self.max_rounds {
            rounds += 1;
            let mut round_inputs = inputs.clone();
            if let Some((message, draft)) = &repair {
                round_inputs.insert(FEEDBACK_FIELD.to_owned(), json!(message));
                round_inputs.insert(DRAFT_FIELD.to_owned(), json!(draft));
            }
            let prediction = match self.module.forward(&round_inputs, options).await {
                Ok(prediction) => prediction,
                Err(e) if best.is_none() => return Err(e),
                Err(e) => {
                    late_error = Some(e.to_string());
                    break;
                }
            };
            if let Some(usage) = &prediction.usage {
                total = Some(total.map_or_else(|| usage.clone(), |t| t.plus(usage)));
            }
            let text = match prediction.fetch(&self.field)? {
                Value::String(text) => text.clone(),
                other => other.to_string(),
            };
            let findings = self.linter.run(&text);
            let p0 = lint::count(&findings, Severity::P0);
            let penalty: f64 = findings.iter().map(|f| f.severity.weight()).sum();
            let better = best
                .as_ref()
                .map_or(true, |(bp0, bpen, _, _)| (p0, penalty) <= (*bp0, *bpen));
            let message = lint::repair_message(&findings, &self.target);
            if better {
                best = Some((p0, penalty, prediction, findings));
            }
            if p0 == 0 {
                break;
            }
            repair = Some((message, text));
        }

        let (p0, _, mut prediction, findings) =
            best.expect("the first round either succeeds or returns its error");
        prediction.usage = total;
        prediction
            .meta
            .insert("refine_rounds".to_owned(), json!(rounds));
        prediction
            .meta
            .insert("refine_clean".to_owned(), json!(p0 == 0));
        prediction.meta.insert(
            "refine_findings".to_owned(),
            serde_json::to_value(&findings).unwrap_or(Value::Null),
        );
        if let Some(error) = late_error {
            prediction
                .meta
                .insert("refine_error".to_owned(), json!(error));
        }
        Ok(prediction)
    }
}

impl<M: Module> Module for Refine<M> {
    fn forward<'a>(
        &'a self,
        inputs: &'a Map<String, Value>,
        options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Prediction, PredictError>> {
        Box::pin(self.run(inputs, options))
    }
}
