//! `ask_user` through the core (../TODO/-1134): the question reaches the
//! frontend, `Op::RespondInput` answers it, conversation-scoped answers are
//! reused within the session and after a resume, and headless exec stops with
//! exit code 73 when nobody can answer.

mod common;

use common::*;
use cosmos_llm::providers::mock::MockProvider;
use cosmos_llm_agent_core::session::SessionLog;
use cosmos_llm_agent_core::{
    run_exec, Core, Event, ExecOptions, ExecStop, OutputFormat, ResumeFrom, EXIT_AWAITING_INPUT,
};
use cosmos_llm_tool::human_input::{CacheKey, InputScope, RespondedBy, UserAnswer};
use cosmos_llm_tool::AgentEvent;
use serde_json::{json, Value};
use tokio_util::sync::CancellationToken;

fn palette() -> Value {
    json!({"prompt": "Which palette?", "options": ["dusk", "neon"], "key": "palette",
           "scope": "conversation"})
}

fn asked(events: &[Event]) -> Vec<String> {
    events
        .iter()
        .filter_map(|e| match e {
            Event::Agent(AgentEvent::InputRequested { request }) => Some(request.id.clone()),
            _ => None,
        })
        .collect()
}

fn resolved(events: &[Event]) -> Vec<RespondedBy> {
    events
        .iter()
        .filter_map(|e| match e {
            Event::Agent(AgentEvent::InputResolved { response, .. }) => Some(response.responded_by),
            _ => None,
        })
        .collect()
}

#[tokio::test]
async fn ask_user_is_answered_by_respond_input_and_cached_for_the_conversation() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mock = MockProvider::new()
        .respond_with_tool_call("ask_user", palette())
        .respond("dusk it is")
        .respond_with_tool_call("ask_user", palette())
        .respond("still dusk");
    let (h, mut rx) = Core::builder(config(cwd.path(), sess.path()))
        .completer(completer(mock))
        .tools(registry())
        .ask_user(true)
        .start()
        .unwrap();
    let log = match until(&mut rx, |e| matches!(e, Event::SessionConfigured { .. }))
        .await
        .pop()
    {
        Some(Event::SessionConfigured {
            log_path: Some(p),
            session_id,
            ..
        }) => (p, session_id),
        other => panic!("{other:?}"),
    };

    h.user_text("pick a palette").await.unwrap();
    let ev = until(&mut rx, |e| {
        matches!(e, Event::Agent(AgentEvent::InputRequested { .. }))
    })
    .await;
    let id = asked(&ev).pop().unwrap();
    h.respond_input(id, UserAnswer::answered(json!("dusk")))
        .await
        .unwrap();
    let ev = until(&mut rx, run_finished).await;
    assert_eq!(resolved(&ev), [RespondedBy::User]);
    let result = ev
        .iter()
        .find_map(|e| match e {
            Event::Agent(AgentEvent::ToolFinished { result, .. }) => Some(result.clone()),
            _ => None,
        })
        .unwrap();
    assert!(!result.is_error, "{}", result.as_text());

    // A second run in the same conversation: answered from the cache, so no
    // question is shown.
    h.user_text("again").await.unwrap();
    let ev = until(&mut rx, run_finished).await;
    assert!(asked(&ev).is_empty());
    assert_eq!(resolved(&ev), [RespondedBy::Cache]);
    h.shutdown().await.unwrap();
    until(&mut rx, |e| matches!(e, Event::ShutdownComplete)).await;

    // The answer is in the log, keyed by the conversation.
    let s = SessionLog::load(&log.0).unwrap();
    assert!(s.warnings.is_empty(), "{:?}", s.warnings);
    assert_eq!(s.answers.len(), 1);
    let (key, values): &(CacheKey, Value) = &s.answers[0];
    assert_eq!(
        (key.scope, key.scope_id.as_str(), key.key.as_str()),
        (InputScope::Conversation, log.1.as_str(), "palette")
    );
    assert_eq!(values, &json!("dusk"));

    // Resumed, the same question is still answered from the cache.
    let mock = MockProvider::new()
        .respond_with_tool_call("ask_user", palette())
        .respond("dusk again");
    let (h, mut rx) = Core::builder(config(cwd.path(), sess.path()))
        .completer(completer(mock))
        .tools(registry())
        .ask_user(true)
        .resume(ResumeFrom::Latest)
        .start()
        .unwrap();
    h.user_text("once more").await.unwrap();
    let ev = until(&mut rx, run_finished).await;
    assert!(asked(&ev).is_empty());
    assert_eq!(resolved(&ev), [RespondedBy::Cache]);
    h.shutdown().await.unwrap();
    until(&mut rx, |e| matches!(e, Event::ShutdownComplete)).await;
}

#[tokio::test]
async fn run_scoped_answers_do_not_outlive_the_run() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let ask = json!({"prompt": "Proceed?", "kind": "confirmation", "key": "go"});
    let mock = MockProvider::new()
        .respond_with_tool_call("ask_user", ask.clone())
        .respond("ok")
        .respond_with_tool_call("ask_user", ask)
        .respond("ok again");
    let (h, mut rx) = Core::builder(config(cwd.path(), sess.path()))
        .completer(completer(mock))
        .tools(registry())
        .ask_user(true)
        .start()
        .unwrap();
    for _ in 0..2 {
        h.user_text("go").await.unwrap();
        let ev = until(&mut rx, |e| {
            matches!(e, Event::Agent(AgentEvent::InputRequested { .. }))
        })
        .await;
        let id = asked(&ev).pop().unwrap();
        h.respond_input(id, UserAnswer::answered(json!(true)))
            .await
            .unwrap();
        let ev = until(&mut rx, run_finished).await;
        assert_eq!(resolved(&ev), [RespondedBy::User]);
    }
    h.shutdown().await.unwrap();
    until(&mut rx, |e| matches!(e, Event::ShutdownComplete)).await;
}

#[tokio::test]
async fn a_declined_question_reaches_the_model_as_an_error() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mock = MockProvider::new()
        .respond_with_tool_call("ask_user", palette())
        .respond("fine, I'll pick");
    let (h, mut rx) = Core::builder(config(cwd.path(), sess.path()))
        .completer(completer(mock))
        .tools(registry())
        .ask_user(true)
        .start()
        .unwrap();
    h.user_text("pick").await.unwrap();
    let ev = until(&mut rx, |e| {
        matches!(e, Event::Agent(AgentEvent::InputRequested { .. }))
    })
    .await;
    let id = asked(&ev).pop().unwrap();
    h.respond_input(
        id,
        UserAnswer::Declined {
            reason: Some("you choose".into()),
        },
    )
    .await
    .unwrap();
    let ev = until(&mut rx, run_finished).await;
    assert!(ev
        .iter()
        .any(|e| matches!(e, Event::Agent(AgentEvent::InputFailed { .. }))));
    let result = ev
        .iter()
        .find_map(|e| match e {
            Event::Agent(AgentEvent::ToolFinished { result, .. }) => Some(result.clone()),
            _ => None,
        })
        .unwrap();
    assert!(result.is_error);
    assert!(
        result.as_text().contains("you choose"),
        "{}",
        result.as_text()
    );
}

async fn exec_with(
    mock: MockProvider,
    output: OutputFormat,
) -> (cosmos_llm_agent_core::ExecResult, String, String) {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (h, mut rx) = Core::builder(config(cwd.path(), sess.path()))
        .completer(completer(mock))
        .tools(registry())
        .ask_user(true)
        .start()
        .unwrap();
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let r = run_exec(
        &h,
        &mut rx,
        "go",
        &ExecOptions::new(output),
        &CancellationToken::new(),
        &mut out,
        &mut err,
    )
    .await
    .unwrap();
    (
        r,
        String::from_utf8(out).unwrap(),
        String::from_utf8(err).unwrap(),
    )
}

#[tokio::test]
async fn headless_exec_stops_with_73_and_the_pending_question() {
    let mock = MockProvider::new()
        .respond_with_tool_call("ask_user", palette())
        .respond("never reached");
    let (r, out, _) = exec_with(mock, OutputFormat::Json).await;
    assert_eq!(r.stop_reason, ExecStop::AwaitingInput);
    assert_eq!(r.exit_code(), EXIT_AWAITING_INPUT);
    let pending = r.pending_input.clone().unwrap();
    assert_eq!(pending.prompt, "Which palette?");
    let printed: Value = serde_json::from_str(out.trim()).unwrap();
    assert_eq!(printed["stop_reason"], "awaiting_input");
    assert_eq!(printed["pending_input"]["key"], "palette");

    let mock = MockProvider::new()
        .respond_with_tool_call("ask_user", palette())
        .respond("never reached");
    let (r, _, err) = exec_with(mock, OutputFormat::Text).await;
    assert_eq!(r.exit_code(), 73);
    let line = err
        .lines()
        .find_map(|l| l.strip_prefix("input needed: "))
        .expect("the question on stderr");
    let req: Value = serde_json::from_str(line).unwrap();
    assert_eq!(req["prompt"], "Which palette?");
}
