//! Proposals, review policies, and idempotent application.
//!
//! Set `COSMOS_BLESS=1` to regenerate the golden files.

use std::fmt::Debug;

use cosmos_llm_evaluate::proposal::{
    gate, GateDecision, Patch, Proposal, ProposalBook, ProposalError, ProposalState,
    ProposalTarget, ReviewPolicy, SourceKind, SourceRef,
};
use cosmos_llm_evaluate::{metrics, Evaluator, ProgramError, Values};
use cosmos_llm_example::Example;
use serde::{de::DeserializeOwned, Serialize};
use serde_json::json;

fn check_golden<T>(name: &str, json: &str, trongo: &str, want: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    if std::env::var_os("COSMOS_BLESS").is_some() {
        let dir = format!("{}/tests/golden", env!("CARGO_MANIFEST_DIR"));
        std::fs::write(
            format!("{dir}/{name}.json"),
            serde_json::to_string_pretty(want).unwrap() + "\n",
        )
        .unwrap();
        #[cfg(feature = "trongo")]
        std::fs::write(
            format!("{dir}/{name}.trongo"),
            cosmos_llm_evaluate::trongo::to_trongo(want).unwrap() + "\n",
        )
        .unwrap();
        return;
    }
    let ir: T = serde_json::from_str(json).unwrap();
    assert_eq!(&ir, want, "{name}.json");
    let back: T = serde_json::from_str(&serde_json::to_string(&ir).unwrap()).unwrap();
    assert_eq!(&back, want);
    #[cfg(feature = "trongo")]
    {
        use cosmos_llm_evaluate::trongo::{from_trongo, to_trongo};
        let ir: T = from_trongo(trongo).unwrap();
        assert_eq!(&ir, want, "{name}.trongo");
        let back: T = from_trongo(&to_trongo(&ir).unwrap()).unwrap();
        assert_eq!(&back, want);
    }
    #[cfg(not(feature = "trongo"))]
    let _ = trongo;
}

fn proposal() -> Proposal {
    Proposal::new(
        ProposalTarget::Memory {
            id: "deploys".into(),
        },
        Patch::Append {
            text: "Deploys need a green CI run first.".into(),
        },
        "the run waited on CI twice",
    )
    .with_source(SourceRef::new(SourceKind::Packet, "pk-1"))
    .with_source(SourceRef::new(SourceKind::Run, "run-7"))
    .with_confidence(0.7)
}

#[test]
fn applying_the_same_proposal_twice_writes_provenance_once() {
    let mut p = proposal();
    p.approve();
    let once = p.apply_text("Deploy from main.\n").unwrap();
    assert_eq!(
        once,
        format!(
            "Deploy from main.\nDeploys need a green CI run first.\n\n\
             Source packet: pk-1\nSource run: run-7\nProposal: {}",
            p.id
        )
    );
    assert_eq!(p.state, ProposalState::Applied);
    let twice = p.apply_text(&once).unwrap();
    assert_eq!(twice, once);
    assert_eq!(twice.matches("Source packet: pk-1").count(), 1);
}

#[test]
fn a_source_line_already_present_is_not_repeated() {
    let mut p = proposal();
    p.approve();
    let out = p.apply_text("Source packet: pk-1").unwrap();
    assert_eq!(out.matches("Source packet: pk-1").count(), 1);
}

#[test]
fn an_unapproved_or_rejected_proposal_is_not_applied() {
    let mut p = proposal();
    assert!(matches!(
        p.apply_text(""),
        Err(ProposalError::NotApproved(_))
    ));
    p.decide(ReviewPolicy::Manual.review(&p));
    assert!(p.apply_text("").is_err());
    p.reject("too specific");
    assert!(matches!(
        p.apply_text(""),
        Err(ProposalError::Rejected { .. })
    ));
}

#[test]
fn eval_gate_rejects_a_patch_that_scores_lower_and_records_both_scores() {
    let policy = ReviewPolicy::AutoIfEvalDelta { min_delta: 0.02 };
    let mut p = proposal();
    let review = policy.review_scores(0.80, 0.75);
    assert_eq!(p.decide(review), GateDecision::Reject);
    let review = p.review.as_ref().unwrap();
    assert_eq!(review.baseline, Some(0.80));
    assert_eq!(review.candidate, Some(0.75));
    assert!(matches!(p.state, ProposalState::Rejected { .. }));

    // A rise of exactly the threshold applies, despite float error.
    assert_eq!(
        policy.review_scores(0.80, 0.82).decision,
        GateDecision::Apply
    );
    assert_eq!(
        policy.review_scores(0.80, 0.81).decision,
        GateDecision::Reject
    );
}

#[test]
fn trusted_sources_apply_without_review() {
    let p = proposal();
    let trusted = ReviewPolicy::AutoIfTrusted {
        sources: vec!["run-7".into()],
    };
    assert_eq!(trusted.review(&p).decision, GateDecision::Apply);
    let untrusted = ReviewPolicy::AutoIfTrusted {
        sources: vec!["run-8".into()],
    };
    assert_eq!(untrusted.review(&p).decision, GateDecision::NeedsReview);
}

#[test]
fn the_gate_runs_the_devset_with_and_without_the_patch() {
    let devset: Vec<Example> = [("2+2", "4"), ("3+3", "6")]
        .iter()
        .map(|(q, a)| {
            Example::from_value(json!({"question": q, "answer": a}))
                .unwrap()
                .with_inputs(["question"])
        })
        .collect();
    let answer = |v: &str| -> Result<Values, ProgramError> {
        Ok(json!({"answer": v}).as_object().unwrap().clone())
    };
    let baseline = move |_: Values| async move { answer("4") };
    let candidate =
        move |i: Values| async move { answer(if i["question"] == "2+2" { "4" } else { "6" }) };
    let evaluator = Evaluator::new(metrics::exact_match("answer", true));
    let policy = ReviewPolicy::AutoIfEvalDelta { min_delta: 0.02 };

    let review =
        tokio_test::block_on(gate(&policy, &evaluator, &devset, &baseline, &candidate)).unwrap();
    assert_eq!(review.decision, GateDecision::Apply);
    assert_eq!(review.baseline, Some(0.5));
    assert_eq!(review.candidate, Some(1.0));

    let review =
        tokio_test::block_on(gate(&policy, &evaluator, &devset, &candidate, &baseline)).unwrap();
    assert_eq!(review.decision, GateDecision::Reject);
}

#[test]
fn demos_are_added_once() {
    let demo = json!({"question": "2+2", "answer": "4"})
        .as_object()
        .unwrap()
        .clone();
    let mut p = Proposal::new(
        ProposalTarget::Demos {
            signature: "qa".into(),
        },
        Patch::Demos {
            demos: vec![demo.clone()],
        },
        "a clean example",
    );
    p.approve();
    let once = p.apply_demos(&[]).unwrap();
    let twice = p.apply_demos(&once).unwrap();
    assert_eq!(twice, vec![demo]);
    assert!(matches!(
        p.apply_text(""),
        Err(ProposalError::WrongPatch(_))
    ));
}

#[test]
fn the_book_keeps_decisions_and_merges_sources() {
    let mut book = ProposalBook::new();
    assert!(book.submit(proposal()));
    let again = proposal().with_source(SourceRef::new(SourceKind::Record, "rec-3"));
    assert!(!book.submit(again));
    let id = proposal().id;
    assert_eq!(book.get(&id).unwrap().provenance.len(), 3);
    book.get_mut(&id).unwrap().reject("no");
    assert!(!book.submit(proposal()));
    assert!(matches!(
        book.get(&id).unwrap().state,
        ProposalState::Rejected { .. }
    ));
    assert_eq!(book.pending().count(), 0);
}

#[test]
fn ids_follow_the_content() {
    assert_eq!(proposal().id, proposal().id);
    assert_eq!(proposal().id.len(), 16);
    let other = Proposal::new(
        ProposalTarget::Skill { id: "s".into() },
        Patch::Replace { text: "x".into() },
        "",
    );
    assert_ne!(other.id, proposal().id);
}

#[test]
fn proposal_book_golden() {
    let mut book = ProposalBook::new();
    let mut applied = proposal();
    applied.approve();
    applied.apply_text("Deploy from main.").unwrap();
    book.submit(applied);

    let mut rejected = Proposal::new(
        ProposalTarget::Instructions {
            signature: "summarize".into(),
        },
        Patch::Replace {
            text: "Summarize in three bullets.".into(),
        },
        "shorter summaries scored better in review",
    )
    .with_source(SourceRef::new(SourceKind::Feedback, "run-9/user_rating"));
    rejected.decide(ReviewPolicy::AutoIfEvalDelta { min_delta: 0.02 }.review_scores(0.8, 0.75));
    book.submit(rejected);

    book.submit(Proposal::new(
        ProposalTarget::Demos {
            signature: "qa".into(),
        },
        Patch::Demos {
            demos: vec![json!({"question": "2+2", "answer": "4"})
                .as_object()
                .unwrap()
                .clone()],
        },
        "a clean example",
    ));
    check_golden(
        "proposal_book",
        include_str!("golden/proposal_book.json"),
        include_str!("golden/proposal_book.trongo"),
        &book,
    );

    let policies = vec![
        ReviewPolicy::Manual,
        ReviewPolicy::AutoIfEvalDelta { min_delta: 0.02 },
        ReviewPolicy::AutoIfTrusted {
            sources: vec!["run-7".into()],
        },
    ];
    check_golden(
        "review_policies",
        include_str!("golden/review_policies.json"),
        include_str!("golden/review_policies.trongo"),
        &policies,
    );
}
