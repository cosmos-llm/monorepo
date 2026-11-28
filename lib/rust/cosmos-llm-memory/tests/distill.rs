//! Rule distillation, driven by `MockProvider` behind a real `Client`, and
//! the proposals it hands out.

#![cfg(feature = "extract")]

use std::sync::Arc;

use cosmos_llm::providers::mock::MockProvider;
use cosmos_llm::{Choice, Client, CompletionResponse, CosmosError};
use cosmos_llm_evaluate::proposal::{
    GateDecision, ProposalError, ProposalTarget, ReviewPolicy, SourceKind, SourceRef,
};
use cosmos_llm_memory::distill::{
    heuristic_rules, merge, DraftSource, FeedbackNote, ModelPass, RuleDistiller, RuleDraft,
    MAX_NOTES,
};
use cosmos_llm_memory::extract::FailureKind;
use cosmos_llm_memory::{
    apply_proposal, rubric_from_snapshot, ApplyError, MemoryEntry, MemoryKind, MemorySnapshot,
    MemorySource, MemoryStore, VfsStore,
};
use cosmos_llm_observe::{Feedback, Verdict};
use serde_json::{json, Value};

fn distiller(mock: MockProvider) -> RuleDistiller {
    RuleDistiller::new(Arc::new(
        Client::from_provider(Box::new(mock)).with_model("mock"),
    ))
}

fn notes() -> Vec<FeedbackNote> {
    vec![
        FeedbackNote::new("n1", "The hero still says lorem ipsum."),
        FeedbackNote::new("n2", "Placeholder copy again in the footer!"),
        FeedbackNote::new("n3", "Make THIS button green."),
        FeedbackNote::new("n4", "Charts need axis labels."),
    ]
}

fn reply(rules: Value, one_off: Value) -> String {
    json!({"rules": rules, "one_off": one_off}).to_string()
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

fn sources(drafts: &[RuleDraft]) -> Vec<DraftSource> {
    drafts.iter().map(|d| d.source).collect()
}

#[tokio::test]
async fn a_model_failure_returns_the_heuristic_drafts() {
    let d = distiller(MockProvider::new().fail_with(|| CosmosError::Server {
        provider: "mock".into(),
        status: 503,
        message: "overloaded".into(),
    }))
    .distill(&MemorySnapshot::default(), &notes())
    .await;
    assert!(
        matches!(
            &d.model,
            ModelPass::Failed {
                failure: FailureKind::Model,
                ..
            }
        ),
        "{:?}",
        d.model
    );
    assert_eq!(d.drafts.len(), 4);
    assert!(d.drafts.iter().all(|r| r.source == DraftSource::Heuristic));
    assert_eq!(
        d.drafts[0].check,
        "Verify future artifacts satisfy: The hero still says lorem ipsum."
    );
    assert_eq!(d.drafts[0].notes, ["n1"]);
}

#[tokio::test]
async fn truncated_and_refused_replies_fall_back_to_heuristics() {
    // The reply would parse, so only the finish reason can fail it.
    let good = reply(
        json!([{"assertion": "No placeholder text", "notes": [1, 2]}]),
        json!([]),
    );
    for (reason, kind) in [
        ("length", FailureKind::Truncated),
        ("max_tokens", FailureKind::Truncated),
        ("content_filter", FailureKind::Refused),
        ("refusal", FailureKind::Refused),
    ] {
        let d = distiller(MockProvider::new().respond_with(finished(&good, reason)))
            .distill(&MemorySnapshot::default(), &notes())
            .await;
        match &d.model {
            ModelPass::Failed { failure, .. } => assert_eq!(*failure, kind, "{reason}"),
            other => panic!("{reason}: {other:?}"),
        }
        assert_eq!(sources(&d.drafts), [DraftSource::Heuristic; 4], "{reason}");
    }
}

#[tokio::test]
async fn an_unparseable_reply_falls_back_to_heuristics() {
    let d = distiller(
        MockProvider::new()
            .respond("no idea")
            .respond("still no idea"),
    )
    .distill(&MemorySnapshot::default(), &notes())
    .await;
    assert!(matches!(
        d.model,
        ModelPass::Failed {
            failure: FailureKind::Parse,
            ..
        }
    ));
    assert_eq!(d.drafts.len(), 4);
}

#[tokio::test]
async fn model_drafts_generalize_and_supersede_heuristic_ones() {
    let rules = json!([
        {"assertion": "No placeholder text ships", "check": "No lorem ipsum or TODO copy anywhere.",
         "verified_by": "lint", "notes": [1, 2]},
        // The same assertion as note 4's heuristic draft.
        {"Assertion": "Charts need axis labels.", "Verified By": "self-check scorecard"},
    ]);
    let d = distiller(MockProvider::new().respond(reply(rules, json!([3]))))
        .distill(&MemorySnapshot::default(), &notes())
        .await;
    assert_eq!(
        d.model,
        ModelPass::Succeeded {
            drafts: 2,
            invalid: 0
        }
    );
    assert_eq!(d.one_off, ["n3"]);
    assert_eq!(sources(&d.drafts), [DraftSource::Llm, DraftSource::Llm]);
    assert_eq!(d.drafts[0].notes, ["n1", "n2"]);
    assert_eq!(d.drafts[0].verified_by, "lint");
    assert_eq!(
        d.drafts[1].check,
        "Verify future artifacts satisfy: Charts need axis labels."
    );
}

#[tokio::test]
async fn uncovered_notes_keep_their_heuristic_drafts() {
    let rules = json!([{"assertion": "No placeholder text ships", "notes": ["1", "#2"]}]);
    let d = distiller(MockProvider::new().respond(reply(rules, json!([]))))
        .distill(&MemorySnapshot::default(), &notes())
        .await;
    let got: Vec<(&str, DraftSource)> = d
        .drafts
        .iter()
        .map(|r| (r.assertion.as_str(), r.source))
        .collect();
    assert_eq!(
        got,
        [
            ("No placeholder text ships", DraftSource::Llm),
            ("Make THIS button green.", DraftSource::Heuristic),
            ("Charts need axis labels.", DraftSource::Heuristic),
        ]
    );
}

#[test]
fn rule_bodies_parse_tolerantly() {
    let ns = notes();
    let text = json!("**Assertion:** Every chart has labelled axes\n- Check: both axes carry a title\nVerified by: scorecard");
    let r = RuleDraft::from_value(&text, &ns).unwrap();
    assert_eq!(
        (
            r.assertion.as_str(),
            r.check.as_str(),
            r.verified_by.as_str()
        ),
        (
            "Every chart has labelled axes",
            "both axes carry a title",
            "scorecard"
        )
    );
    let bare = RuleDraft::from_value(&json!("Keep copy under 12 words"), &ns).unwrap();
    assert_eq!(bare.assertion, "Keep copy under 12 words");
    assert_eq!(bare.verified_by, "self-check scorecard");

    let camel = RuleDraft::from_value(
        &json!({"rule": "Use the brand blue", "verifiedBy": "lint", "from": "4, 9"}),
        &ns,
    )
    .unwrap();
    assert_eq!(camel.verified_by, "lint");
    assert_eq!(camel.notes, ["n4"], "out-of-range numbers are ignored");

    assert!(RuleDraft::from_value(&json!({"check": "x"}), &ns).is_none());
    assert!(RuleDraft::from_value(&json!(3), &ns).is_none());
}

#[tokio::test]
async fn invalid_rules_are_counted() {
    let rules = json!([{"check": "no assertion"}, 7, {"assertion": "Use sentence case"}]);
    let d = distiller(MockProvider::new().respond(reply(rules, json!([]))))
        .distill(&MemorySnapshot::default(), &notes()[..1])
        .await;
    assert_eq!(
        d.model,
        ModelPass::Succeeded {
            drafts: 1,
            invalid: 2
        }
    );
}

#[test]
fn merge_prefers_the_model_draft_with_the_same_assertion() {
    let heuristic = heuristic_rules(&[
        FeedbackNote::new("a", "No lorem ipsum."),
        FeedbackNote::new("b", "no  LOREM ipsum"),
    ]);
    assert_eq!(heuristic.len(), 1, "restated notes share a draft");
    assert_eq!(heuristic[0].notes, ["a", "b"]);
    let llm = vec![RuleDraft::new(
        "No Lorem Ipsum!",
        "c",
        "v",
        DraftSource::Llm,
    )];
    let merged = merge(llm, heuristic);
    assert_eq!(sources(&merged), [DraftSource::Llm]);
}

#[tokio::test]
async fn notes_and_drafts_are_capped() {
    let many: Vec<FeedbackNote> = (0..30)
        .map(|i| FeedbackNote::new(format!("n{i}"), format!("Distinct complaint number {i}")))
        .collect();
    let d = RuleDistiller::heuristic_only()
        .distill(&MemorySnapshot::default(), &many)
        .await;
    assert_eq!(d.notes_dropped.len(), 30 - MAX_NOTES);
    assert_eq!(d.notes_dropped[0], "n24");
    assert_eq!(d.drafts.len(), 8);
    assert_eq!(d.over_cap, MAX_NOTES - 8);
}

#[tokio::test]
async fn rules_already_in_memory_are_dropped_and_listed_for_the_model() {
    let existing = MemoryEntry::new(MemoryKind::Rule, "Charts need axis labels", "Check: axes.");
    let snapshot = MemorySnapshot::new(vec![existing], Default::default());
    let mock = MockProvider::new().respond(reply(json!([]), json!([])));
    let d = distiller(mock).distill(&snapshot, &notes()).await;
    assert_eq!(d.known, 1);
    assert!(d
        .drafts
        .iter()
        .all(|r| r.assertion != "Charts need axis labels."));
}

#[test]
fn feedback_with_a_reason_becomes_a_note() {
    let f = Feedback::thumbs("run-7", false, Some("  wrong file  ".into()));
    let note = FeedbackNote::from_feedback(&f).unwrap();
    assert_eq!(note.id, f.id());
    assert_eq!(note.text, "wrong file");
    assert_eq!(note.verdict, Some(Verdict::Negative));
    assert!(FeedbackNote::from_feedback(&Feedback::thumbs("run-8", true, None)).is_none());
}

#[tokio::test]
async fn proposals_are_written_only_once_approved() {
    let d = RuleDistiller::heuristic_only()
        .distill(&MemorySnapshot::default(), &notes()[3..])
        .await;
    let mut p = d.proposals().remove(0);
    assert_eq!(
        p.target,
        ProposalTarget::Memory {
            id: "rule_charts_need_axis_labels".into()
        }
    );
    assert_eq!(p.provenance, [SourceRef::new(SourceKind::Feedback, "n4")]);

    let mut store = VfsStore::in_memory("memory");
    assert_eq!(
        p.decide(ReviewPolicy::Manual.review(&p)),
        GateDecision::NeedsReview
    );
    assert!(matches!(
        apply_proposal(&mut store, &mut p),
        Err(ApplyError::Proposal(ProposalError::NotApproved(_)))
    ));
    assert!(store.snapshot().unwrap().entries.is_empty());

    p.approve();
    let applied = apply_proposal(&mut store, &mut p).unwrap();
    assert!(applied.written);
    let snap = store.snapshot().unwrap();
    let e = snap.get("rule_charts_need_axis_labels").unwrap();
    assert_eq!(e.kind, MemoryKind::Rule);
    assert_eq!(e.source, Some(MemorySource::Heuristic));
    assert!(e.body.contains("Source feedback: n4"));
    assert!(snap.index.is_active(&e.id));
    let rubric = rubric_from_snapshot(&snap);
    assert_eq!(
        rubric.rules[0].check,
        "Verify future artifacts satisfy: Charts need axis labels."
    );

    // Unlinked by a person, then applied again: nothing is written, and the
    // entry stays off.
    store.set_active(&e.id, false).unwrap();
    let again = apply_proposal(&mut store, &mut p).unwrap();
    assert!(!again.written);
    assert!(!store.snapshot().unwrap().index.is_active(&e.id));
}

#[tokio::test]
async fn a_rejected_proposal_is_not_written() {
    let d = RuleDistiller::heuristic_only()
        .distill(&MemorySnapshot::default(), &notes()[..1])
        .await;
    let mut p = d.proposals().remove(0);
    p.decide(ReviewPolicy::AutoIfEvalDelta { min_delta: 0.02 }.review_scores(0.8, 0.79));
    let mut store = VfsStore::in_memory("memory");
    assert!(matches!(
        apply_proposal(&mut store, &mut p),
        Err(ApplyError::Proposal(ProposalError::Rejected { .. }))
    ));
}
