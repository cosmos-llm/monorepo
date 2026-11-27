//! Typed human input: the cache, the timeout policy (on paused tokio time),
//! the `ask_user` tool inside the loop, and the IR goldens.

use cosmos_llm_tool::human_input::{
    HumanInputRequest, HumanInputResponse, InputError, InputKind, InputScope, OnTimeout, Question,
    Questionnaire, RespondedBy, UserAnswer,
};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::json;
use std::time::Duration;

fn requests() -> Vec<HumanInputRequest> {
    vec![
        HumanInputRequest::choice("call_1", "Which palette?", ["dusk", "neon"])
            .with_key("palette")
            .with_scope(InputScope::Conversation),
        HumanInputRequest::confirmation("call_2", "Deploy to staging?")
            .with_timeout(Duration::from_secs(30), OnTimeout::Default)
            .with_default(json!(false)),
        HumanInputRequest::form(
            "brief",
            "Tell me about the project",
            json!({"type": "object", "properties": {"name": {"type": "string"}},
                   "required": ["name"]}),
        )
        .with_scope(InputScope::Project)
        .with_timeout(Duration::from_secs(600), OnTimeout::Skip),
        HumanInputRequest::new("o1", InputKind::OauthPrompt, "Sign in to GitHub")
            .with_detail(json!({"url": "https://github.com/login/oauth/authorize"})),
    ]
}

fn responses() -> Vec<HumanInputResponse> {
    vec![
        HumanInputResponse::new(json!("dusk"), RespondedBy::User),
        HumanInputResponse::new(json!("dusk"), RespondedBy::Cache),
        HumanInputResponse::new(json!(false), RespondedBy::Timeout),
        HumanInputResponse::new(json!(false), RespondedBy::Default),
        HumanInputResponse::skipped(),
    ]
}

fn answers() -> Vec<UserAnswer> {
    vec![
        UserAnswer::answered(json!({"name": "atlas"})),
        UserAnswer::Declined {
            reason: Some("not now".into()),
        },
        UserAnswer::Unavailable,
    ]
}

fn errors() -> Vec<InputError> {
    vec![
        InputError::Declined { reason: None },
        InputError::TimedOut { after_ms: 30_000 },
        InputError::Unavailable,
        InputError::Invalid {
            message: "$: expected boolean, got string".into(),
        },
        InputError::Interrupted,
    ]
}

fn questionnaire() -> Questionnaire {
    Questionnaire::new(vec![
        Question::new("audience", "Who is it for?"),
        Question::new("tone", "Formal or casual?")
            .with_schema(json!({"type": "string", "enum": ["formal", "casual"]})),
        Question::new("notes", "Anything else?").optional(),
    ])
}

#[cfg(feature = "agent")]
fn events() -> Vec<cosmos_llm_tool::AgentEvent> {
    use cosmos_llm_tool::AgentEvent;
    vec![
        AgentEvent::InputRequested {
            request: requests().remove(0),
        },
        AgentEvent::InputResolved {
            request_id: "call_1".into(),
            response: HumanInputResponse::new(json!("dusk"), RespondedBy::User),
        },
        AgentEvent::InputFailed {
            request_id: "call_2".into(),
            error: InputError::TimedOut { after_ms: 30_000 },
        },
    ]
}

fn check<T>(name: &str, json_src: &str, trongo_src: &str, expected: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + std::fmt::Debug,
{
    let from_json: T = serde_json::from_str(json_src).unwrap_or_else(|e| panic!("{name}: {e}"));
    assert_eq!(&from_json, expected, "{name}.json");
    let back: T = serde_json::from_str(&serde_json::to_string(&from_json).unwrap()).unwrap();
    assert_eq!(&back, expected, "{name} json round trip");
    #[cfg(feature = "trongo")]
    {
        use cosmos_llm_tool::trongo::{from_trongo, to_trongo};
        let from_t: T = from_trongo(trongo_src).unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!(&from_t, expected, "{name}.trongo");
        let dumped = to_trongo(&from_t).unwrap();
        assert_eq!(&from_trongo::<T>(&dumped).unwrap(), expected, "{name} dump");
    }
    let _ = trongo_src;
}

macro_rules! golden {
    ($test:ident, $file:literal, $expected:expr) => {
        #[test]
        fn $test() {
            check(
                $file,
                include_str!(concat!("golden/", $file, ".json")),
                include_str!(concat!("golden/", $file, ".trongo")),
                &$expected,
            );
        }
    };
}

golden!(
    human_input_request_golden,
    "human_input_request",
    requests()
);
golden!(
    human_input_response_golden,
    "human_input_response",
    responses()
);
golden!(user_answer_golden, "user_answer", answers());
golden!(input_error_golden, "input_error", errors());
golden!(questionnaire_golden, "questionnaire", questionnaire());
#[cfg(feature = "agent")]
golden!(input_event_golden, "input_event", events());

/// Regenerates these goldens: `UPDATE_GOLDEN=1 cargo test --all-features
/// --test human_input regenerate`. Review the diff before committing.
#[cfg(all(feature = "trongo", feature = "agent"))]
#[test]
fn regenerate() {
    if std::env::var_os("UPDATE_GOLDEN").is_none() {
        return;
    }
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/golden");
    fn write<T: Serialize>(dir: &str, name: &str, v: &T) {
        std::fs::write(
            format!("{dir}/{name}.json"),
            serde_json::to_string_pretty(v).unwrap() + "\n",
        )
        .unwrap();
        std::fs::write(
            format!("{dir}/{name}.trongo"),
            cosmos_llm_tool::trongo::to_trongo(v).unwrap() + "\n",
        )
        .unwrap();
    }
    write(dir, "human_input_request", &requests());
    write(dir, "human_input_response", &responses());
    write(dir, "user_answer", &answers());
    write(dir, "input_error", &errors());
    write(dir, "questionnaire", &questionnaire());
    write(dir, "input_event", &events());
}

#[cfg(feature = "agent")]
mod gate {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::time::Duration;

    use cosmos_llm_tool::human_input::{
        Asker, FnAsker, HumanInputGate, HumanInputRequest, InputError, InputScope, NoAsker,
        OnTimeout, RespondedBy, ScopeIds, UserAnswer,
    };
    use cosmos_llm_tool::{event_channel, AgentEvent};
    use futures_util::future::BoxFuture;
    use serde_json::json;

    /// Counts how often it is asked, answering with `values`.
    fn counting(values: serde_json::Value) -> (Arc<AtomicUsize>, Arc<dyn Asker>) {
        let n = Arc::new(AtomicUsize::new(0));
        let seen = Arc::clone(&n);
        let asker = FnAsker::new(move |_req: &HumanInputRequest| {
            seen.fetch_add(1, Ordering::SeqCst);
            UserAnswer::answered(values.clone())
        });
        (n, Arc::new(asker))
    }

    /// Never answers.
    struct Silent;

    impl Asker for Silent {
        fn ask<'a>(&'a self, _req: &'a HumanInputRequest) -> BoxFuture<'a, UserAnswer> {
            Box::pin(std::future::pending())
        }
    }

    fn palette(options: &[&str]) -> HumanInputRequest {
        HumanInputRequest::choice("q", "Which palette?", options.iter().copied())
            .with_key("palette")
            .with_scope(InputScope::Conversation)
    }

    #[tokio::test]
    async fn an_unchanged_schema_is_answered_from_the_cache_and_a_changed_one_asks_again() {
        let (asked, asker) = counting(json!("dusk"));
        let gate = HumanInputGate::new(asker).with_scope_ids(ScopeIds::new("r1", "c1", "p1"));

        let first = gate
            .request(&palette(&["dusk", "neon"]), None)
            .await
            .unwrap();
        assert_eq!(first.responded_by, RespondedBy::User);
        let again = gate
            .request(&palette(&["dusk", "neon"]), None)
            .await
            .unwrap();
        assert_eq!(again.responded_by, RespondedBy::Cache);
        assert_eq!(again.values, Some(json!("dusk")));
        assert_eq!(asked.load(Ordering::SeqCst), 1);

        let changed = gate
            .request(&palette(&["dusk", "neon", "noon"]), None)
            .await
            .unwrap();
        assert_eq!(changed.responded_by, RespondedBy::User);
        assert_eq!(asked.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn scopes_decide_which_answers_still_hold() {
        let (asked, asker) = counting(json!(true));
        let gate = HumanInputGate::new(asker).with_scope_ids(ScopeIds::new("r1", "c1", "p1"));
        let run = HumanInputRequest::confirmation("a", "ok?").with_key("ok");
        let project = run.clone().with_key("ok-p").with_scope(InputScope::Project);
        gate.request(&run, None).await.unwrap();
        gate.request(&project, None).await.unwrap();
        assert_eq!(asked.load(Ordering::SeqCst), 2);

        // A new run and a new conversation: the run answer is gone, the
        // project answer holds.
        gate.set_scope_id(InputScope::Run, "r2");
        gate.set_scope_id(InputScope::Conversation, "c2");
        assert_eq!(
            gate.request(&run, None).await.unwrap().responded_by,
            RespondedBy::User
        );
        assert_eq!(
            gate.request(&project, None).await.unwrap().responded_by,
            RespondedBy::Cache
        );
        assert_eq!(asked.load(Ordering::SeqCst), 3);
    }

    #[tokio::test(start_paused = true)]
    async fn on_timeout_default_resolves_with_the_default_after_the_timeout() {
        let gate = HumanInputGate::new(Arc::new(Silent));
        let req = HumanInputRequest::confirmation("d", "Deploy?")
            .with_timeout(Duration::from_secs(30), OnTimeout::Default)
            .with_default(json!(false));
        let start = tokio::time::Instant::now();
        let r = gate.request(&req, None).await.unwrap();
        assert_eq!(r.responded_by, RespondedBy::Timeout);
        assert_eq!(r.values, Some(json!(false)));
        assert_eq!(start.elapsed(), Duration::from_secs(30));

        // A timeout default is not an answer: the next asking waits again.
        let r = gate.request(&req, None).await.unwrap();
        assert_eq!(r.responded_by, RespondedBy::Timeout);
    }

    #[tokio::test(start_paused = true)]
    async fn skip_and_abort_on_timeout() {
        let gate = HumanInputGate::new(Arc::new(Silent));
        let skip = HumanInputRequest::confirmation("s", "?")
            .with_timeout(Duration::from_millis(500), OnTimeout::Skip);
        let r = gate.request(&skip, None).await.unwrap();
        assert_eq!((r.values, r.responded_by), (None, RespondedBy::Timeout));

        let abort = HumanInputRequest::confirmation("a", "?")
            .with_timeout(Duration::from_secs(2), OnTimeout::Abort)
            .with_default(json!(true));
        assert_eq!(
            gate.request(&abort, None).await,
            Err(InputError::TimedOut { after_ms: 2000 })
        );
        // Default with no default to give falls back to abort.
        let bare = HumanInputRequest::confirmation("b", "?")
            .with_timeout(Duration::from_secs(1), OnTimeout::Default);
        assert!(matches!(
            gate.request(&bare, None).await,
            Err(InputError::TimedOut { .. })
        ));
    }

    #[tokio::test(start_paused = true)]
    async fn the_gate_default_timeout_applies_to_requests_without_one() {
        let gate = HumanInputGate::new(Arc::new(Silent))
            .with_default_timeout(Duration::from_secs(5), OnTimeout::Skip);
        let start = tokio::time::Instant::now();
        let r = gate
            .request(&HumanInputRequest::confirmation("x", "?"), None)
            .await
            .unwrap();
        assert_eq!(r.responded_by, RespondedBy::Timeout);
        assert_eq!(start.elapsed(), Duration::from_secs(5));
    }

    #[tokio::test]
    async fn headless_uses_the_default_or_fails() {
        let gate = HumanInputGate::new(Arc::new(NoAsker));
        let with = HumanInputRequest::confirmation("w", "?").with_default(json!(true));
        let r = gate.request(&with, None).await.unwrap();
        assert_eq!(r.responded_by, RespondedBy::Default);
        assert_eq!(
            gate.request(&HumanInputRequest::confirmation("n", "?"), None)
                .await,
            Err(InputError::Unavailable)
        );
    }

    #[tokio::test]
    async fn an_invalid_answer_is_refused_and_not_cached() {
        let (asked, asker) = counting(json!("yes"));
        let gate = HumanInputGate::new(asker);
        let req = HumanInputRequest::confirmation("c", "?");
        assert!(matches!(
            gate.request(&req, None).await,
            Err(InputError::Invalid { .. })
        ));
        assert!(gate.request(&req, None).await.is_err());
        assert_eq!(asked.load(Ordering::SeqCst), 2);

        let declined = HumanInputGate::new(Arc::new(FnAsker::new(|_req: &HumanInputRequest| {
            UserAnswer::Declined { reason: None }
        })));
        assert_eq!(
            declined.request(&req, None).await,
            Err(InputError::Declined { reason: None })
        );
    }

    #[tokio::test]
    async fn events_show_a_question_only_when_someone_is_asked() {
        let (_, asker) = counting(json!("dusk"));
        let gate = HumanInputGate::new(asker);
        let (tx, mut rx) = event_channel(16);
        let req = palette(&["dusk"]);
        gate.request(&req, Some(&tx)).await.unwrap();
        gate.request(&req, Some(&tx)).await.unwrap();
        drop(tx);
        let mut kinds = Vec::new();
        while let Some(e) = rx.recv().await {
            kinds.push(match e {
                AgentEvent::InputRequested { request } => format!("requested:{}", request.id),
                AgentEvent::InputResolved { response, .. } => {
                    format!("resolved:{:?}", response.responded_by)
                }
                other => panic!("unexpected {other:?}"),
            });
        }
        assert_eq!(kinds, ["requested:q", "resolved:User", "resolved:Cache"]);
    }
}

#[cfg(feature = "agent")]
mod in_the_loop {
    use std::sync::Arc;

    use cosmos_llm::providers::mock::MockProvider;
    use cosmos_llm::providers::Provider;
    use cosmos_llm::{
        CancellationToken, CompletionRequest, CompletionResponse, CompletionStream, ContentBlock,
        CosmosError, Message,
    };
    use cosmos_llm_tool::human_input::{
        ask_user_tool, FnAsker, HumanInputGate, HumanInputRequest, UserAnswer, ASK_USER_TOOL,
    };
    use cosmos_llm_tool::{event_channel, AgentEvent, AgentLoop, Completer, Registry};
    use futures_util::future::BoxFuture;
    use serde_json::json;

    struct Spy(MockProvider);

    impl Completer for Spy {
        fn completion<'a>(
            &'a self,
            req: &'a CompletionRequest,
        ) -> BoxFuture<'a, Result<CompletionResponse, CosmosError>> {
            Box::pin(async move { Provider::completion(&self.0, req).await })
        }

        fn stream<'a>(
            &'a self,
            req: &'a CompletionRequest,
        ) -> BoxFuture<'a, Result<CompletionStream, CosmosError>> {
            Box::pin(async move { Provider::stream_completion(&self.0, req).await })
        }
    }

    fn ask(id: &str) -> ContentBlock {
        ContentBlock::ToolUse {
            id: id.into(),
            name: ASK_USER_TOOL.into(),
            input: json!({"prompt": "Which palette?", "options": ["dusk", "neon"],
                          "key": "palette"}),
        }
    }

    #[tokio::test]
    async fn ask_user_pauses_the_run_and_answers_from_the_cache_the_second_time() {
        let gate = Arc::new(HumanInputGate::new(Arc::new(FnAsker::new(
            |req: &HumanInputRequest| {
                assert_eq!(req.prompt, "Which palette?");
                UserAnswer::answered(json!("neon"))
            },
        ))));
        let mut registry = Registry::new();
        registry.register(ask_user_tool(Arc::clone(&gate)));
        let agent = AgentLoop::new(registry).with_model("m");
        let spy = Spy(MockProvider::new()
            .respond_with_blocks(vec![ask("call_1")])
            .respond_with_blocks(vec![ask("call_2")])
            .respond("neon it is"));

        let (tx, mut rx) = event_channel(256);
        let mut history = vec![Message::user("make it pretty")];
        let outcome = agent
            .run_on(&spy, &mut history, &tx, &CancellationToken::new())
            .await
            .unwrap();
        drop(tx);
        assert_eq!(outcome.text, "neon it is");

        let mut seen = Vec::new();
        while let Some(e) = rx.recv().await {
            match e {
                AgentEvent::InputRequested { request } => seen.push(format!("ask:{}", request.id)),
                AgentEvent::InputResolved {
                    request_id,
                    response,
                } => seen.push(format!("{request_id}:{:?}", response.responded_by)),
                AgentEvent::ToolFinished { call_id, result } => {
                    assert!(!result.is_error, "{call_id}: {}", result.as_text());
                    let v: serde_json::Value = serde_json::from_str(&result.as_text()).unwrap();
                    assert_eq!(v["values"], "neon");
                    seen.push(format!("done:{call_id}"));
                }
                _ => {}
            }
        }
        assert_eq!(
            seen,
            [
                "ask:call_1",
                "call_1:User",
                "done:call_1",
                "call_2:Cache",
                "done:call_2"
            ]
        );
    }
}
