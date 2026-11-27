//! `Refine` against a scripted model: lint findings go back as feedback
//! until no P0 finding is left.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use cosmos_llm_adapter::Message;
use cosmos_llm_evaluate::lint::{LintRule, Linter, Severity};
use cosmos_llm_predict::{
    repair_inputs, CallOptions, Completion, LanguageModel, Module, Predict, PredictError, Refine,
    Usage,
};
use cosmos_llm_signature::Signature;
use futures_util::future::BoxFuture;
use serde_json::{json, Map, Value};

enum Reply {
    Text(String),
    Truncated,
}

#[derive(Default)]
struct Scripted {
    replies: Mutex<VecDeque<Reply>>,
    seen: Mutex<Vec<Vec<Message>>>,
}

impl Scripted {
    fn new(replies: Vec<Reply>) -> Arc<Self> {
        Arc::new(Self {
            replies: Mutex::new(replies.into()),
            seen: Mutex::default(),
        })
    }

    fn calls(&self) -> usize {
        self.seen.lock().unwrap().len()
    }

    fn prompt(&self, index: usize) -> String {
        self.seen.lock().unwrap()[index]
            .iter()
            .map(|m| m.content.clone())
            .collect::<Vec<_>>()
            .join("\n")
    }
}

impl LanguageModel for Scripted {
    fn complete<'a>(
        &'a self,
        messages: &'a [Message],
        _options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Completion, PredictError>> {
        self.seen.lock().unwrap().push(messages.to_vec());
        let reply = self.replies.lock().unwrap().pop_front();
        Box::pin(async move {
            match reply {
                Some(Reply::Text(text)) => Ok(Completion {
                    text,
                    usage: Some(Usage {
                        prompt_tokens: 10,
                        completion_tokens: 5,
                        cost: None,
                    }),
                    finish_reason: Some("stop".to_owned()),
                }),
                Some(Reply::Truncated) => Err(PredictError::Truncated {
                    max_tokens: Some(16),
                    completion: "[[ ## copy ## ]]\nhalf".to_owned(),
                }),
                None => Err(PredictError::Model("script exhausted".into())),
            }
        })
    }

    fn identity(&self) -> String {
        "scripted".to_owned()
    }
}

fn copy(text: &str) -> Reply {
    Reply::Text(format!("[[ ## copy ## ]]\n{text}\n\n[[ ## done ## ]]"))
}

fn refine(model: &Arc<Scripted>, rounds: usize) -> Refine<Predict> {
    let sig = repair_inputs(&Signature::parse("brief -> copy").unwrap()).unwrap();
    let model: Arc<dyn LanguageModel> = model.clone();
    Refine::new(
        Predict::new(sig, model),
        Arc::new(Linter::default_pack()),
        "copy",
    )
    .target("landing copy")
    .max_rounds(rounds)
    .unwrap()
}

fn inputs() -> Map<String, Value> {
    json!({ "brief": "a build tool" })
        .as_object()
        .unwrap()
        .clone()
}

#[tokio::test]
async fn stops_as_soon_as_no_p0_is_left_and_reports_rounds() {
    let model = Scripted::new(vec![
        copy("Builds are 10x faster. TODO: pricing"),
        copy("Lorem ipsum for now."),
        copy("Builds finish in four minutes."),
        copy("never reached"),
    ]);
    let prediction = refine(&model, 5)
        .forward(&inputs(), &CallOptions::default())
        .await
        .unwrap();

    assert_eq!(prediction.values["copy"], "Builds finish in four minutes.");
    assert_eq!(model.calls(), 3);
    assert_eq!(prediction.meta["refine_rounds"], 3);
    assert_eq!(prediction.meta["refine_clean"], true);
    assert_eq!(prediction.meta["refine_findings"], json!([]));
    assert_eq!(prediction.usage.as_ref().unwrap().prompt_tokens, 30);

    // The first prompt has no feedback; the second carries the findings and
    // the rejected draft.
    assert!(!model.prompt(0).contains("<lint"));
    let second = model.prompt(1);
    assert!(
        second.contains("<lint target=\"landing copy\">"),
        "{second}"
    );
    assert!(second.contains("[P0] invented-metric"), "{second}");
    assert!(second.contains("Builds are 10x faster. TODO: pricing"));
    assert!(model.prompt(2).contains("[P0] filler-copy"));
}

#[tokio::test]
async fn a_clean_first_draft_costs_one_call() {
    let model = Scripted::new(vec![copy("Builds finish in four minutes.")]);
    let prediction = refine(&model, 3)
        .forward(&inputs(), &CallOptions::default())
        .await
        .unwrap();
    assert_eq!(model.calls(), 1);
    assert_eq!(prediction.meta["refine_rounds"], 1);
}

#[tokio::test]
async fn out_of_rounds_returns_the_round_with_fewest_blockers() {
    let model = Scripted::new(vec![
        copy("TODO lorem ipsum 10x faster"),
        copy("TODO only"),
        copy("lorem ipsum and TODO"),
    ]);
    let prediction = refine(&model, 3)
        .forward(&inputs(), &CallOptions::default())
        .await
        .unwrap();
    assert_eq!(prediction.values["copy"], "TODO only");
    assert_eq!(prediction.meta["refine_rounds"], 3);
    assert_eq!(prediction.meta["refine_clean"], false);
    assert_eq!(
        prediction.meta["refine_findings"][0]["id"],
        "unresolved-placeholder"
    );
}

#[tokio::test]
async fn p1_findings_alone_do_not_trigger_a_repair() {
    let model = Scripted::new(vec![copy("An amazing tool."), copy("never reached")]);
    let linter =
        Linter::new([LintRule::new("hype", Severity::P1, "(?i)amazing", "Hype.")]).unwrap();
    let sig = Signature::parse("brief -> copy").unwrap();
    let dyn_model: Arc<dyn LanguageModel> = model.clone();
    let prediction = Refine::new(Predict::new(sig, dyn_model), Arc::new(linter), "copy")
        .forward(&inputs(), &CallOptions::default())
        .await
        .unwrap();
    assert_eq!(model.calls(), 1);
    assert_eq!(prediction.meta["refine_clean"], true);
    assert_eq!(prediction.meta["refine_findings"][0]["id"], "hype");
}

#[tokio::test]
async fn a_truncated_repair_keeps_the_draft_in_hand() {
    let model = Scripted::new(vec![copy("TODO"), Reply::Truncated]);
    let prediction = refine(&model, 3)
        .forward(&inputs(), &CallOptions::default())
        .await
        .unwrap();
    assert_eq!(prediction.values["copy"], "TODO");
    assert_eq!(prediction.meta["refine_rounds"], 2);
    assert_eq!(prediction.meta["refine_clean"], false);
    assert!(prediction.meta["refine_error"]
        .as_str()
        .unwrap()
        .contains("cut off"));
}

#[tokio::test]
async fn a_truncated_first_draft_is_an_error() {
    let model = Scripted::new(vec![Reply::Truncated]);
    let err = refine(&model, 3)
        .forward(&inputs(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(matches!(err, PredictError::Truncated { .. }), "{err}");
}

#[test]
fn zero_rounds_is_a_config_error() {
    let model = Scripted::new(vec![]);
    let dyn_model: Arc<dyn LanguageModel> = model;
    let predict = Predict::new(Signature::parse("brief -> copy").unwrap(), dyn_model);
    let refine = Refine::new(predict, Arc::new(Linter::default_pack()), "copy");
    assert!(matches!(refine.max_rounds(0), Err(PredictError::Config(_))));
}
