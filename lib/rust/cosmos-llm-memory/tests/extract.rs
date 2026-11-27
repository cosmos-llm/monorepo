//! The extractor, driven by `MockProvider` behind a real `Client`, so the
//! predict backend's finish-reason handling is the code under test.

#![cfg(feature = "extract")]

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use cosmos_llm::providers::mock::MockProvider;
use cosmos_llm::{Choice, Client, CompletionResponse, CosmosError};
use cosmos_llm_adapter::Message;
use cosmos_llm_memory::extract::{
    admission_score, AttemptOutcome, ExtractMode, ExtractionAttempt, ExtractionInput, Extractor,
    FailureKind, MemoryEntryDraft, SkipReason, DEVSET,
};
use cosmos_llm_memory::{
    MemoryConfig, MemoryEntry, MemoryKind, MemorySource, MemoryStore, VfsStore,
};
use cosmos_llm_predict::{CallOptions, Completion, LanguageModel, PredictError};
use futures_util::future::BoxFuture;
use serde_json::{json, Value};

/// Counts the calls that reach the client.
struct Counting {
    client: Client,
    calls: AtomicUsize,
    prompts: Mutex<Vec<Vec<Message>>>,
}

impl LanguageModel for Counting {
    fn complete<'a>(
        &'a self,
        messages: &'a [Message],
        options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Completion, PredictError>> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        self.prompts.lock().unwrap().push(messages.to_vec());
        LanguageModel::complete(&self.client, messages, options)
    }

    fn identity(&self) -> String {
        "counting".into()
    }
}

fn model(mock: MockProvider) -> Arc<Counting> {
    Arc::new(Counting {
        client: Client::from_provider(Box::new(mock)).with_model("mock"),
        calls: AtomicUsize::new(0),
        prompts: Mutex::default(),
    })
}

fn extractor(m: &Arc<Counting>) -> Extractor {
    Extractor::new(m.clone())
}

fn reply(entries: Value) -> String {
    json!({ "entries": entries }).to_string()
}

fn draft(kind: &str, name: &str) -> Value {
    json!({"type": kind, "name": name, "description": format!("about {name}"), "body": format!("{name} is true.")})
}

fn finished(text: &str, finish_reason: &str) -> CompletionResponse {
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

fn turn() -> ExtractionInput {
    ExtractionInput::new("I lead the payments team; please keep replies short.")
        .in_conversation("conv-1")
        .with_reply("Will do.")
}

fn store() -> VfsStore {
    VfsStore::in_memory("memory")
}

fn failure(a: &ExtractionAttempt) -> FailureKind {
    match &a.outcome {
        AttemptOutcome::Failed { failure, .. } => *failure,
        other => panic!("expected a failure, got {other:?}"),
    }
}

#[tokio::test]
async fn seven_valid_drafts_come_back_and_six_are_kept() {
    let names = ["a", "b", "c", "d", "e", "f", "g"];
    let entries: Vec<Value> = names.iter().map(|n| draft("user", n)).collect();
    let m = model(MockProvider::new().respond(reply(Value::Array(entries))));
    let attempt = extractor(&m).extract(&mut store(), &turn()).await;

    let kept: Vec<&str> = attempt.proposed().iter().map(|d| d.name.as_str()).collect();
    assert_eq!(kept, ["a", "b", "c", "d", "e", "f"]);
    let AttemptOutcome::Succeeded { dropped, .. } = &attempt.outcome else {
        panic!("{attempt:?}")
    };
    assert_eq!(dropped.over_cap, 1);
}

#[tokio::test]
async fn the_same_turn_extracted_twice_calls_the_model_once() {
    let m = model(
        MockProvider::new()
            .respond(reply(json!([draft("feedback", "Short replies")])))
            .respond(reply(json!([]))),
    );
    let ex = extractor(&m);
    let mut s = store();
    let first = ex.extract(&mut s, &turn()).await;
    assert!(first.succeeded());
    assert!(first.key.is_some());

    let second = ex.extract(&mut s, &turn()).await;
    assert_eq!(
        second.outcome,
        AttemptOutcome::Skipped {
            reason: SkipReason::AlreadyExtracted
        }
    );
    assert_eq!(second.key, first.key);
    assert_eq!(m.calls.load(Ordering::SeqCst), 1);

    // Another conversation, or the same words with no conversation id, is a
    // different turn.
    let other = ex.extract(&mut s, &turn().in_conversation("conv-2")).await;
    assert!(other.succeeded());
    assert_eq!(m.calls.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn without_a_conversation_id_every_call_runs() {
    let m = model(
        MockProvider::new()
            .respond(reply(json!([])))
            .respond(reply(json!([]))),
    );
    let ex = extractor(&m);
    let input = ExtractionInput::new("hello");
    assert_eq!(input.key(), None);
    assert!(ex.extract(&mut store(), &input).await.succeeded());
    assert!(ex.extract(&mut store(), &input).await.succeeded());
    assert_eq!(m.calls.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn a_provider_error_does_not_record_the_key_and_the_retry_runs() {
    let m = model(
        MockProvider::new()
            .fail_with(|| CosmosError::Server {
                provider: "mock".into(),
                status: 503,
                message: "overloaded".into(),
            })
            .respond(reply(json!([draft("project", "Ledger migration")]))),
    );
    let ex = extractor(&m);
    let mut s = store();
    let failed = ex.extract(&mut s, &turn()).await;
    assert_eq!(failure(&failed), FailureKind::Model);

    let retry = ex.extract(&mut s, &turn()).await;
    assert!(retry.succeeded(), "{retry:?}");
    assert_eq!(retry.proposed()[0].name, "Ledger migration");
    assert_eq!(m.calls.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn truncated_and_refused_replies_fail_and_stay_retryable() {
    // Each reply would parse, so only the finish reason can fail it.
    let good = reply(json!([draft("user", "Payments lead")]));
    for (reason, kind) in [
        ("length", FailureKind::Truncated),
        ("max_tokens", FailureKind::Truncated),
        ("content_filter", FailureKind::Refused),
        ("refusal", FailureKind::Refused),
    ] {
        let m = model(
            MockProvider::new()
                .respond_with(finished(&good, reason))
                .respond_with(finished(&good, "stop")),
        );
        let ex = extractor(&m).mode(ExtractMode::Write);
        let mut s = store();
        s.set_config(&MemoryConfig::default().with_write(true))
            .unwrap();

        let failed = ex.extract(&mut s, &turn()).await;
        assert_eq!(failure(&failed), kind, "{reason}");
        assert!(failed.written().is_empty());
        assert!(s.snapshot().unwrap().entries.is_empty(), "{reason}: wrote");

        let retry = ex.extract(&mut s, &turn()).await;
        assert!(retry.succeeded(), "{reason}: {retry:?}");
        assert_eq!(retry.written(), ["user_payments_lead"]);
        assert_eq!(m.calls.load(Ordering::SeqCst), 2, "{reason}");
    }
}

#[tokio::test]
async fn an_unparseable_reply_fails_after_the_correction_turn() {
    let m = model(
        MockProvider::new()
            .respond("Nothing to remember here.")
            .respond("Still nothing."),
    );
    let ex = extractor(&m);
    let a = ex.extract(&mut store(), &turn()).await;
    assert_eq!(failure(&a), FailureKind::Parse);
    assert_eq!(m.calls.load(Ordering::SeqCst), 2);
    assert!(!a.succeeded());
}

#[tokio::test]
async fn a_code_fenced_json_reply_parses() {
    let fenced = format!(
        "```json\n{}\n```",
        reply(json!([draft("reference", "PAY board")]))
    );
    let m = model(MockProvider::new().respond(fenced));
    let a = extractor(&m).extract(&mut store(), &turn()).await;
    assert_eq!(
        a.proposed(),
        [MemoryEntryDraft::new(
            MemoryKind::Reference,
            "PAY board",
            "about PAY board",
            "PAY board is true."
        )]
    );
}

#[tokio::test]
async fn post_processing_filters_dedupes_and_checks_the_store() {
    let mut s = store();
    s.put(
        &MemoryEntry::new(MemoryKind::Feedback, "Short replies", "Keep it short."),
        false,
    )
    .unwrap();
    let entries = json!([
        draft("feedback", "short replies "),   // known in the store, though inactive
        draft("mood", "Cheerful"),             // unknown type
        draft("rule", "No lorem"),             // a kind the extractor does not keep
        {"type": "user", "name": "", "body": "x"},
        "not an object",
        draft("user", "Payments lead"),
        draft("user", "PAYMENTS LEAD"),        // repeated in the reply
        {"type": "user", "name": "Night owl", "body": "Works late."},
    ]);
    let m = model(MockProvider::new().respond(reply(entries)));
    let a = extractor(&m)
        .filter(|d| d.name != "Night owl")
        .extract(&mut s, &turn())
        .await;
    let AttemptOutcome::Succeeded {
        proposed, dropped, ..
    } = &a.outcome
    else {
        panic!("{a:?}")
    };
    assert_eq!(proposed.len(), 1);
    assert_eq!(proposed[0].name, "Payments lead");
    assert_eq!(
        (
            dropped.invalid,
            dropped.repeated,
            dropped.over_cap,
            dropped.known
        ),
        (5, 1, 0, 1)
    );
}

#[tokio::test]
async fn write_mode_proposes_until_the_config_allows_writes() {
    let entries = reply(json!([draft("user", "Payments lead")]));
    let m = model(
        MockProvider::new()
            .respond(entries.clone())
            .respond(entries),
    );
    let ex = extractor(&m).mode(ExtractMode::Write);
    let mut s = store();

    let proposed = ex.extract(&mut s, &turn()).await;
    assert_eq!(proposed.mode, ExtractMode::Propose);
    assert_eq!(proposed.proposed().len(), 1);
    assert!(s.snapshot().unwrap().entries.is_empty());

    s.set_config(&MemoryConfig::default().with_write(true))
        .unwrap();
    let written = ex.extract(&mut s, &turn().in_conversation("conv-2")).await;
    assert_eq!(written.mode, ExtractMode::Write);
    assert_eq!(written.written(), ["user_payments_lead"]);
    let snap = s.snapshot().unwrap();
    let e = snap.get("user_payments_lead").unwrap();
    assert_eq!(e.source, Some(MemorySource::Llm));
    assert!(e.updated_at.is_some());
    assert!(snap.index.is_active("user_payments_lead"));
}

#[tokio::test]
async fn names_that_slug_the_same_get_distinct_ids() {
    let mut s = store();
    s.set_config(&MemoryConfig::default().with_write(true))
        .unwrap();
    s.put(&MemoryEntry::new(MemoryKind::User, "a-b", "x"), true)
        .unwrap();
    let m = model(MockProvider::new().respond(reply(json!([draft("user", "a b")]))));
    let a = extractor(&m)
        .mode(ExtractMode::Write)
        .extract(&mut s, &turn())
        .await;
    assert_eq!(a.written(), ["user_a_b_2"]);
}

#[tokio::test]
async fn skips_without_calling_the_model() {
    let m = model(MockProvider::new());
    let ex = extractor(&m);
    let empty = ex
        .extract(
            &mut store(),
            &ExtractionInput::new("   ").in_conversation("c"),
        )
        .await;
    assert_eq!(
        empty.outcome,
        AttemptOutcome::Skipped {
            reason: SkipReason::EmptyMessage
        }
    );

    let mut off = store();
    off.set_config(&MemoryConfig::default().with_read(false))
        .unwrap();
    let disabled = ex.extract(&mut off, &turn()).await;
    assert_eq!(
        disabled.outcome,
        AttemptOutcome::Skipped {
            reason: SkipReason::MemoryDisabled
        }
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn the_payload_carries_existing_memory_and_capped_messages() {
    let mut s = store();
    s.put(
        &MemoryEntry::new(MemoryKind::Feedback, "Short replies", "Keep it short.")
            .with_description("brevity"),
        true,
    )
    .unwrap();
    let m = model(MockProvider::new().respond(reply(json!([]))));
    let long = "x".repeat(5000);
    let input = ExtractionInput::new(long.clone()).with_reply(long);
    let a = extractor(&m).extract(&mut s, &input).await;
    assert!(a.succeeded());
    assert_eq!(a.user_preview.chars().count(), 200);

    let prompt = &m.prompts.lock().unwrap()[0];
    let system = &prompt[0].content;
    assert!(system.contains("It will plausibly still be true in a week."));
    let user = &prompt.last().unwrap().content;
    assert!(user.contains("- **Short replies** — brevity"));
    assert!(user.contains(&"x".repeat(4000)));
    assert!(!user.contains(&"x".repeat(4001)));
}

#[tokio::test]
async fn every_attempt_reaches_the_observer() {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let sink = seen.clone();
    let m = model(MockProvider::new().respond(reply(json!([]))));
    let ex = extractor(&m).on_attempt(move |a| sink.lock().unwrap().push(a.clone()));
    let mut s = store();
    ex.extract(&mut s, &turn()).await;
    ex.extract(&mut s, &turn()).await;
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 2);
    assert!(seen[0].succeeded());
    assert!(matches!(seen[1].outcome, AttemptOutcome::Skipped { .. }));
}

#[test]
fn the_devset_loads_and_its_labels_are_valid_drafts() {
    let format = cosmos_llm_example::devset::format("jsonl").unwrap();
    let examples = cosmos_llm_example::devset::read(
        DEVSET,
        format,
        &["existing_memory", "user_message", "assistant_reply"],
    )
    .unwrap();
    assert!(examples.len() >= 10);
    let mut junk = 0;
    for ex in &examples {
        let labels = ex.labels();
        let entries = labels["entries"].as_array().unwrap();
        let drafts: Vec<MemoryEntryDraft> = entries
            .iter()
            .map(|v| MemoryEntryDraft::from_value(v).expect("a valid label"))
            .collect();
        assert!(drafts.iter().all(|d| d.name.chars().count() <= 60));
        assert!(drafts.iter().all(|d| d.description.chars().count() <= 140));
        assert_eq!(admission_score(&drafts, &drafts), 1.0);
        junk += usize::from(drafts.is_empty());
    }
    assert!(junk >= 4, "the devset needs junk turns too");
}
