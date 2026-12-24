//! Predictors driven by a scripted `LanguageModel`, which doubles as proof
//! that the model is swappable without the client crate.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use cosmos_llm_adapter::Message;
use cosmos_llm_cache::{CacheStore, MemoryStore};
use cosmos_llm_example::Example;
use cosmos_llm_predict::{
    strategy, BestOfN, CallOptions, Completion, LanguageModel, Module, Parts, Predict,
    PredictError, Router, Usage,
};
use cosmos_llm_signature::Signature;
use futures_util::future::BoxFuture;
use serde_json::{json, Map, Value};

/// Replies from a script, and records every request.
#[derive(Default)]
struct Scripted {
    replies: Mutex<VecDeque<Result<String, String>>>,
    seen: Mutex<Vec<(Vec<Message>, CallOptions)>>,
}

impl Scripted {
    fn new<I: IntoIterator<Item = &'static str>>(replies: I) -> Arc<Self> {
        Arc::new(Self {
            replies: Mutex::new(replies.into_iter().map(|r| Ok(r.to_owned())).collect()),
            seen: Mutex::default(),
        })
    }

    fn then_fail(self: &Arc<Self>, message: &str) -> Arc<Self> {
        self.replies
            .lock()
            .unwrap()
            .push_back(Err(message.to_owned()));
        Arc::clone(self)
    }

    fn calls(&self) -> usize {
        self.seen.lock().unwrap().len()
    }

    fn request(&self, index: usize) -> (Vec<Message>, CallOptions) {
        self.seen.lock().unwrap()[index].clone()
    }
}

impl LanguageModel for Scripted {
    fn complete<'a>(
        &'a self,
        messages: &'a [Message],
        options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Completion, PredictError>> {
        self.seen
            .lock()
            .unwrap()
            .push((messages.to_vec(), options.clone()));
        let reply = self.replies.lock().unwrap().pop_front();
        Box::pin(async move {
            match reply {
                Some(Ok(text)) => Ok(Completion {
                    text,
                    usage: Some(Usage {
                        prompt_tokens: 10,
                        completion_tokens: 2,
                        cost: Some(0.01),
                    }),
                    finish_reason: None,
                }),
                Some(Err(message)) => Err(PredictError::Model(message.into())),
                None => Err(PredictError::Model("script exhausted".into())),
            }
        })
    }

    fn identity(&self) -> String {
        "scripted".to_owned()
    }
}

fn answer(text: &str) -> String {
    format!("[[ ## answer ## ]]\n{text}\n\n[[ ## done ## ]]")
}

fn leak(text: String) -> &'static str {
    Box::leak(text.into_boxed_str())
}

fn qa() -> Signature {
    Signature::parse("question -> answer: int").unwrap()
}

fn inputs(value: Value) -> Map<String, Value> {
    value.as_object().unwrap().clone()
}

#[tokio::test]
async fn renders_asks_and_parses() {
    let model = Scripted::new([leak(answer("4"))]);
    let prediction = Predict::new(qa(), model.clone())
        .call(&json!({ "question": "2+2?" }))
        .await
        .unwrap();

    assert_eq!(prediction.values, inputs(json!({ "answer": 4 })));
    assert_eq!((prediction.attempts, prediction.cached), (1, false));
    let (messages, _) = model.request(0);
    assert_eq!(messages[0].role, "system");
    assert!(messages.last().unwrap().content.contains("2+2?"));
}

#[tokio::test]
async fn an_unparseable_reply_gets_one_correction_turn() {
    let model = Scripted::new(["The answer is four.", leak(answer("4"))]);
    let prediction = Predict::new(qa(), model.clone())
        .call(&json!({ "question": "2+2?" }))
        .await
        .unwrap();

    assert_eq!(prediction.attempts, 2);
    let (retry, _) = model.request(1);
    let n = retry.len();
    assert_eq!(retry[n - 2], Message::assistant("The answer is four."));
    assert!(retry[n - 1]
        .content
        .starts_with("That response could not be parsed"));
    // Both attempts reached the model, so both are paid for.
    assert_eq!(prediction.usage.unwrap().prompt_tokens, 20);
}

#[tokio::test]
async fn parse_failures_surface_after_the_retry_budget() {
    let model = Scripted::new(["nope", "still nope"]);
    let err = Predict::new(qa(), model.clone())
        .call(&json!({ "question": "2+2?" }))
        .await
        .unwrap_err();
    match err {
        PredictError::Parse {
            attempts,
            completion,
            ..
        } => {
            assert_eq!((attempts, completion.as_str()), (2, "still nope"));
        }
        other => panic!("expected a parse error, got {other}"),
    }

    let model = Scripted::new(["nope"]);
    let err = Predict::new(qa(), model.clone())
        .max_parse_retries(0)
        .call(&json!({ "question": "2+2?" }))
        .await
        .unwrap_err();
    assert!(matches!(err, PredictError::Parse { attempts: 1, .. }));
    assert_eq!(model.calls(), 1);
}

#[tokio::test]
async fn inputs_are_checked_against_the_signature() {
    let model = Scripted::new([]);
    let err = Predict::new(qa(), model.clone())
        .call(&json!({ "q": "?" }))
        .await
        .unwrap_err();
    assert!(
        err.to_string()
            .contains("missing required input field 'question'"),
        "{err}"
    );
    assert_eq!(model.calls(), 0);
}

#[tokio::test]
async fn a_cached_reply_is_served_without_calling_the_model() {
    let model = Scripted::new([leak(answer("4"))]);
    let predict = Predict::new(qa(), model.clone()).cache(Arc::new(MemoryStore::new(10)));

    let first = predict.call(&json!({ "question": "2+2?" })).await.unwrap();
    let second = predict.call(&json!({ "question": "2+2?" })).await.unwrap();
    assert_eq!(model.calls(), 1);
    assert!(!first.cached && second.cached);
    assert_eq!(first.values, second.values);
    assert!(second.usage.is_none(), "a cache hit costs nothing");
}

#[tokio::test]
async fn chain_of_thought_asks_for_reasoning_first() {
    let reply =
        "[[ ## reasoning ## ]]\n2 and 2 make 4.\n\n[[ ## answer ## ]]\n4\n\n[[ ## done ## ]]";
    let model = Scripted::new([reply]);
    let cot = Predict::chain_of_thought(qa(), model.clone()).unwrap();
    let prediction = cot.call(&json!({ "question": "2+2?" })).await.unwrap();

    assert_eq!(
        prediction.values.keys().collect::<Vec<_>>(),
        ["reasoning", "answer"]
    );
    let system = &model.request(0).0[0].content;
    assert!(system.find("reasoning").unwrap() < system.find("answer (an integer)").unwrap());

    let taken = Signature::parse("q -> reasoning, answer").unwrap();
    assert!(Predict::chain_of_thought(taken, model).is_err());
}

#[tokio::test]
async fn demos_are_rendered_as_prior_turns() {
    let model = Scripted::new([leak(answer("6"))]);
    let demo = Example::from_value(json!({ "question": "1+1?", "answer": 2 })).unwrap();
    Predict::new(qa(), model.clone())
        .demos(vec![demo])
        .call(&json!({ "question": "3+3?" }))
        .await
        .unwrap();

    let roles: Vec<String> = model.request(0).0.into_iter().map(|m| m.role).collect();
    assert_eq!(roles, ["system", "user", "assistant", "user"]);
}

#[tokio::test]
async fn adapter_params_reach_the_model_but_explicit_options_win() {
    let model = Scripted::new([r#"{"answer": 4}"#, r#"{"answer": 4}"#]);
    let adapter: Arc<dyn cosmos_llm_adapter::Adapter> =
        Arc::from(cosmos_llm_adapter::adapter("json_schema").unwrap());
    let predict = Predict::new(qa(), model.clone()).adapter(adapter);

    predict.call(&json!({ "question": "2+2?" })).await.unwrap();
    assert_eq!(
        model.request(0).1.extra["response_format"]["type"],
        "json_schema"
    );

    let mut options = CallOptions::default();
    options
        .extra
        .insert("response_format".into(), json!({ "type": "text" }));
    predict
        .forward(&inputs(json!({ "question": "2+2?" })), &options)
        .await
        .unwrap();
    assert_eq!(
        model.request(1).1.extra["response_format"],
        json!({ "type": "text" })
    );
}

#[tokio::test]
async fn per_call_options_layer_over_predictor_defaults() {
    let model = Scripted::new([leak(answer("4"))]);
    let defaults = CallOptions {
        model: Some("small".into()),
        temperature: Some(0.0),
        ..CallOptions::default()
    };
    let call = CallOptions {
        temperature: Some(0.7),
        ..CallOptions::default()
    };
    Predict::new(qa(), model.clone())
        .options(defaults)
        .forward(&inputs(json!({ "question": "2+2?" })), &call)
        .await
        .unwrap();
    let (_, sent) = model.request(0);
    assert_eq!(
        (sent.model.as_deref(), sent.temperature),
        (Some("small"), Some(0.7))
    );
}

#[tokio::test]
async fn best_of_n_keeps_the_top_draw_and_stops_at_the_threshold() {
    let model = Scripted::new([leak(answer("3")), leak(answer("9")), leak(answer("5"))]);
    let predict = Predict::new(qa(), model.clone()).cache(Arc::new(MemoryStore::new(10)));
    let best = BestOfN::new(predict, 3, |_, p| p.values["answer"].as_f64().unwrap())
        .unwrap()
        .threshold(9.0)
        .temperature(0.9);

    let prediction = best
        .forward(&inputs(json!({ "question": "?" })), &CallOptions::default())
        .await
        .unwrap();
    assert_eq!(prediction.values["answer"], 9);
    assert_eq!(prediction.meta["best_of_n_attempts"], 2);
    assert_eq!(model.calls(), 2, "the threshold ended sampling early");
    // Each draw is salted, so the cache did not replay the first one.
    let (_, first) = model.request(0);
    let (_, second) = model.request(1);
    assert_ne!(first.cache_salt, second.cache_salt);
    assert_eq!(first.temperature, Some(0.9));
    assert_eq!(
        prediction.usage.unwrap().completion_tokens,
        4,
        "usage covers every draw"
    );
}

#[tokio::test]
async fn best_of_n_skips_failed_draws_and_reports_when_all_fail() {
    let model = Scripted::new([]).then_fail("overloaded");
    let model = model.then_fail("overloaded again");
    let predict = Predict::new(qa(), model.clone()).max_parse_retries(0);
    let best = BestOfN::new(predict, 2, |_, _| 1.0).unwrap();
    let err = best
        .forward(&inputs(json!({ "question": "?" })), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(
        matches!(err, PredictError::AllAttemptsFailed { attempts: 2, .. }),
        "{err}"
    );
    assert!(err.to_string().contains("overloaded again"));

    assert!(BestOfN::new(Predict::new(qa(), model), 0, |_, _| 1.0).is_err());
}

#[tokio::test]
async fn state_round_trips_instructions_and_demos() {
    let model = Scripted::new([]);
    let demo = Example::from_value(json!({ "question": "1+1?", "answer": 2 })).unwrap();
    let tuned = Predict::new(qa(), model.clone())
        .with_instructions("Add.")
        .demos(vec![demo]);
    let state = tuned.dump_state();

    let mut fresh = Predict::new(qa(), model);
    fresh.load_state(&state).unwrap();
    assert_eq!(fresh.signature().instructions(), "Add.");
    assert_eq!(fresh.demo_examples().len(), 1);
    assert!(fresh.load_state(&json!({ "demos": "nope" })).is_err());
}

#[tokio::test]
async fn strategies_resolve_by_name_and_alias() {
    let reply = "[[ ## reasoning ## ]]\nr\n\n[[ ## answer ## ]]\n1\n\n[[ ## done ## ]]";
    let model = Scripted::new([reply]);
    let module = strategy("COT", Parts::new(qa(), model)).unwrap();
    let prediction = module
        .forward(&inputs(json!({ "question": "?" })), &CallOptions::default())
        .await
        .unwrap();
    assert!(prediction.values.contains_key("reasoning"));

    let err = strategy("tree_of_thought", Parts::new(qa(), Scripted::new([])))
        .err()
        .unwrap();
    assert!(
        err.to_string()
            .starts_with("unknown strategy 'tree_of_thought'; available:"),
        "{err}"
    );
}

#[tokio::test]
async fn model_errors_are_reported_as_such() {
    let model = Scripted::new([]).then_fail("401 unauthorized");
    let err = Predict::new(qa(), model)
        .call(&json!({ "question": "?" }))
        .await
        .unwrap_err();
    assert_eq!(err.to_string(), "language model error: 401 unauthorized");
}

#[cfg(feature = "client")]
#[tokio::test]
async fn the_client_is_a_language_model() {
    use cosmos_llm::{providers::mock::MockProvider, Client};

    let client = Client::from_provider(Box::new(MockProvider::new().respond(answer("4"))))
        .with_model("mock");
    assert_eq!(client.identity(), "mock");
    let prediction = Predict::new(qa(), Arc::new(client))
        .call(&json!({ "question": "2+2?" }))
        .await
        .unwrap();
    assert_eq!(prediction.values["answer"], 4);
}

#[cfg(feature = "client")]
mod finish_reasons {
    use super::*;
    use cosmos_llm::{providers::mock::MockProvider, Choice, Client, CompletionResponse};

    fn reply(text: &str, finish_reason: &str) -> CompletionResponse {
        CompletionResponse {
            id: Some("resp".into()),
            model: Some("mock-model".into()),
            choices: vec![Choice {
                index: 0,
                message: cosmos_llm::Message::assistant(text),
                finish_reason: Some(finish_reason.into()),
                tool_calls: vec![],
            }],
            usage: None,
            route: None,
        }
    }

    fn client(mock: MockProvider) -> Arc<Client> {
        Arc::new(Client::from_provider(Box::new(mock)).with_model("mock"))
    }

    async fn first_error(finish_reason: &str, options: CallOptions) -> PredictError {
        // A reply that would parse, so only the finish reason can fail it.
        let model = client(MockProvider::new().respond_with(reply(&answer("4"), finish_reason)));
        Predict::new(qa(), model)
            .options(options)
            .call(&json!({ "question": "2+2?" }))
            .await
            .unwrap_err()
    }

    #[tokio::test]
    async fn a_normal_stop_is_a_prediction_and_reports_its_finish_reason() {
        for reason in ["stop", "end_turn", "stop_sequence", "STOP", "something_new"] {
            let model = client(MockProvider::new().respond_with(reply(&answer("4"), reason)));
            let prediction = Predict::new(qa(), model)
                .call(&json!({ "question": "2+2?" }))
                .await
                .unwrap();
            assert_eq!(prediction.values["answer"], 4);
            assert_eq!(prediction.finish_reason.as_deref(), Some(reason));
        }
    }

    #[tokio::test]
    async fn a_reply_cut_off_at_the_token_limit_is_truncated() {
        for reason in [
            "length",
            "max_tokens",
            "MAX_TOKENS",
            "model_context_window_exceeded",
        ] {
            let options = CallOptions {
                max_tokens: Some(16),
                ..CallOptions::default()
            };
            match first_error(reason, options).await {
                PredictError::Truncated {
                    max_tokens,
                    completion,
                } => {
                    assert_eq!(max_tokens, Some(16), "{reason}");
                    assert_eq!(completion, answer("4"));
                }
                other => panic!("{reason}: expected Truncated, got {other:?}"),
            }
        }
    }

    #[tokio::test]
    async fn truncated_reports_the_provider_default_when_no_limit_was_set() {
        let err = first_error("length", CallOptions::default()).await;
        assert!(
            matches!(
                err,
                PredictError::Truncated {
                    max_tokens: None,
                    ..
                }
            ),
            "{err:?}"
        );
        assert_eq!(
            err.to_string(),
            "the model's reply was cut off at the token limit (provider default)"
        );
    }

    #[tokio::test]
    async fn an_extra_max_tokens_is_the_limit_in_effect() {
        let mut options = CallOptions {
            max_tokens: Some(16),
            ..CallOptions::default()
        };
        options.extra.insert("max_tokens".into(), json!(64));
        let err = first_error("length", options).await;
        assert!(
            matches!(
                err,
                PredictError::Truncated {
                    max_tokens: Some(64),
                    ..
                }
            ),
            "{err:?}"
        );
    }

    #[tokio::test]
    async fn a_withheld_or_declined_reply_is_refused() {
        for reason in ["content_filter", "refusal", "SAFETY", "recitation"] {
            match first_error(reason, CallOptions::default()).await {
                PredictError::Refused { reason: got } => assert_eq!(got, reason),
                other => panic!("{reason}: expected Refused, got {other:?}"),
            }
        }
    }

    #[tokio::test]
    async fn a_provider_error_mid_reply_is_a_model_error() {
        let err = first_error("error", CallOptions::default()).await;
        assert!(matches!(err, PredictError::Model(_)), "{err:?}");
    }

    #[tokio::test]
    async fn a_truncated_reply_is_not_cached() {
        let model = client(
            MockProvider::new()
                .respond_with(reply(&answer("4"), "length"))
                .respond_with(reply(&answer("5"), "stop")),
        );
        let predict = Predict::new(qa(), model).cache(Arc::new(MemoryStore::new(10)));
        let question = json!({ "question": "2+2?" });

        let err = predict.call(&question).await.unwrap_err();
        assert!(matches!(err, PredictError::Truncated { .. }), "{err:?}");

        let retry = predict.call(&question).await.unwrap();
        assert!(!retry.cached, "the truncated reply must not be replayed");
        assert_eq!(retry.values["answer"], 5);

        let replay = predict.call(&question).await.unwrap();
        assert!(replay.cached);
        assert_eq!(replay.finish_reason.as_deref(), Some("stop"));
    }

    #[tokio::test]
    async fn a_refusal_is_not_retried_as_a_parse_failure() {
        // An unparseable refusal followed by a good reply: a parse retry would
        // reach the second step and succeed.
        let model = client(
            MockProvider::new()
                .respond_with(reply("I can't help with that.", "refusal"))
                .respond_with(reply(&answer("4"), "stop")),
        );
        let err = Predict::new(qa(), model)
            .max_parse_retries(3)
            .call(&json!({ "question": "2+2?" }))
            .await
            .unwrap_err();
        assert!(matches!(err, PredictError::Refused { .. }), "{err:?}");
    }

    #[tokio::test]
    async fn a_truncated_unparseable_reply_is_not_retried_either() {
        let model = client(
            MockProvider::new()
                .respond_with(reply("[[ ## answer ## ]]\n", "max_tokens"))
                .respond_with(reply(&answer("4"), "end_turn")),
        );
        let err = Predict::new(qa(), model)
            .call(&json!({ "question": "2+2?" }))
            .await
            .unwrap_err();
        assert!(matches!(err, PredictError::Truncated { .. }), "{err:?}");
    }
}

#[tokio::test]
async fn prepare_describes_the_request_that_call_sends() {
    let model = Scripted::new([leak(answer("4"))]);
    let cache = Arc::new(MemoryStore::new(8));
    let predict = Predict::new(qa(), model.clone())
        .options(CallOptions {
            model: Some("m".into()),
            ..CallOptions::default()
        })
        .cache(cache.clone());
    let question = json!({ "question": "2+2?" });

    let prepared = predict.prepare(&question).unwrap();
    assert_eq!(model.calls(), 0);
    assert!(cache.get(&prepared.request_key).unwrap().is_none());

    predict.call(&question).await.unwrap();
    let (messages, options) = model.request(0);
    assert_eq!((messages, options), (prepared.messages, prepared.options));
    assert!(cache.get(&prepared.request_key).unwrap().is_some());
}

#[test]
fn the_inputs_key_follows_the_inputs_alone() {
    let predict = Predict::new(qa(), Scripted::new([]));
    let key = |p: &Predict, q: &str| p.prepare(&json!({ "question": q })).unwrap().inputs_key;
    let base = key(&predict, "2+2?");

    let other_model = predict.clone().options(CallOptions {
        model: Some("other".into()),
        temperature: Some(1.0),
        ..CallOptions::default()
    });
    assert_eq!(base, key(&other_model, "2+2?"));
    assert_eq!(base, key(&predict.with_instructions("Think."), "2+2?"));
    assert_ne!(base, key(&predict, "2+3?"));
}

#[test]
fn an_outside_answer_is_held_to_the_signature() {
    let model = Scripted::new([]);
    let predict = Predict::new(qa(), model.clone());

    let given = predict
        .accept(&json!({ "answer": "4", "aside": "easy" }))
        .unwrap();
    assert_eq!(given.values, inputs(json!({ "answer": 4 })));
    assert_eq!((given.attempts, given.cached), (0, false));
    assert!(given.usage.is_none());
    assert!(matches!(
        predict.accept(&json!({})),
        Err(PredictError::Signature(_))
    ));
    assert!(matches!(
        predict.accept(&json!([4])),
        Err(PredictError::Config(_))
    ));

    assert_eq!(
        predict.accept_reply(&answer("4")).unwrap().values,
        given.values
    );
    assert!(matches!(
        predict.accept_reply("four"),
        Err(PredictError::Parse { attempts: 1, .. })
    ));
    assert_eq!(model.calls(), 0);
}

fn asking(id: &str) -> CallOptions {
    CallOptions {
        model: Some(id.to_owned()),
        extra: inputs(json!({ "provider": {}, "reasoning": {} })),
        ..CallOptions::default()
    }
}

#[tokio::test]
async fn a_router_strips_the_prefix_and_the_unwanted_keys() {
    let (hosted, local) = (Scripted::new(["h"]), Scripted::new(["l"]));
    let router =
        Router::new()
            .fallback(hosted.clone())
            .route_without("local", local.clone(), ["provider"]);

    router
        .complete(&[], &asking("local:llama:8b"))
        .await
        .unwrap();
    let (_, sent) = local.request(0);
    assert_eq!(sent.model.as_deref(), Some("llama:8b"));
    assert_eq!(sent.extra, inputs(json!({ "reasoning": {} })));

    // Not a routed prefix: untouched.
    router
        .complete(&[], &asking("openai/x:free"))
        .await
        .unwrap();
    assert_eq!(hosted.request(0).1, asking("openai/x:free"));
}

#[tokio::test]
async fn a_router_says_why_a_backend_is_missing() {
    let router = Router::new().unavailable("openai", "set OPENAI_API_KEY");
    for (id, expected) in [("openai:x", "set OPENAI_API_KEY"), ("x", "no backend")] {
        let error = router.complete(&[], &asking(id)).await.unwrap_err();
        assert!(matches!(&error, PredictError::Config(m) if m.contains(expected)));
        assert!(!error.is_retryable());
    }
}

#[tokio::test]
async fn cached_replies_belong_to_the_routed_backend() {
    let model = Scripted::new([leak(answer("4"))]);
    let cache = Arc::new(MemoryStore::new(8));
    let ask = |model: Arc<dyn LanguageModel>, id: &str| {
        Predict::new(qa(), model)
            .options(CallOptions {
                model: Some(id.to_owned()),
                ..CallOptions::default()
            })
            .cache(cache.clone())
    };
    let question = json!({ "question": "2+2?" });
    ask(model.clone(), "a/b").call(&question).await.unwrap();

    // The same model behind a router: its cached reply still answers.
    let router = Arc::new(
        Router::new()
            .fallback(model.clone())
            .unavailable("local", "not here"),
    );
    let hit = ask(router.clone(), "a/b").call(&question).await.unwrap();
    assert!(hit.cached);
    assert_eq!(model.calls(), 1);
    assert_eq!(router.identity_for(&asking("a/b")), "scripted");
    assert_eq!(router.identity_for(&asking("local:x")), "router");
}
