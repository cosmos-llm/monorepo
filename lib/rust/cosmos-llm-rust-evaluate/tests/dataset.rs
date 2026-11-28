//! Devsets from eval records.
//!
//! Set `COSMOS_BLESS=1` to regenerate the golden files.

use std::fmt::Debug;

use cosmos_llm_evaluate::dataset::{Dataset, Exclusion, ExclusionReason};
use cosmos_llm_observe::objects::{ObjectStore, Sensitivity};
use cosmos_llm_observe::record::{EvalRecord, Reason, RecordBuilder, RecordOutcome};
use cosmos_llm_observe::Redactor;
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

fn run(id: &str) -> RecordBuilder {
    EvalRecord::builder(id, Redactor::builtin())
        .input("question", json!("2+2?"))
        .output("answer", json!("4"))
        .prompt_digest("d")
        .model("m")
        .outcome(RecordOutcome::Success)
        .traced()
}

#[test]
fn a_run_without_a_prompt_digest_is_excluded_under_require_complete() {
    let no_digest = EvalRecord::builder("b", Redactor::builtin())
        .model("m")
        .outcome(RecordOutcome::Success)
        .traced()
        .build();
    let records = vec![run("a").build(), no_digest];

    let built = Dataset::from_records(&records).build();
    assert_eq!(built.included, ["a"]);
    assert_eq!(built.excluded.len(), 1);
    assert_eq!(built.excluded[0].run_id, "b");
    assert_eq!(
        built.excluded[0].reason,
        ExclusionReason::Incomplete {
            reasons: vec![Reason::PromptIdentityMissing]
        }
    );

    let lenient = Dataset::from_records(&records)
        .require_complete(false)
        .build();
    assert_eq!(lenient.included, ["a", "b"]);
}

#[test]
fn a_private_record_is_not_included_without_promote() {
    let store = ObjectStore::memory();
    let private = run("p")
        .freeze(
            "scan",
            &store,
            &[0xff, 0xd8],
            "image/jpeg",
            Sensitivity::Internal,
        )
        .build();
    let declared = run("q").sensitivity(Sensitivity::Secret).build();
    let records = vec![private.clone(), declared];

    let built = Dataset::from_records(&records).build();
    assert!(built.examples.is_empty());
    assert_eq!(
        built.excluded[0].reason,
        ExclusionReason::NeedsPromotion {
            sensitivity: Sensitivity::Private
        }
    );

    let built = Dataset::from_records(&records).promote(&private).build();
    assert_eq!(built.included, ["p"]);
    assert_eq!(built.examples[0].inputs()["scan"]["type"], "object");
    assert_eq!(built.examples[0].input_keys(), ["question", "scan"]);
}

#[test]
fn records_that_disagree_about_a_run_collide() {
    let records = vec![
        run("a").build(),
        run("a").build(),
        run("b").build(),
        run("b").output("answer", json!("5")).build(),
    ];
    let built = Dataset::from_records(&records).build();
    assert_eq!(built.included, ["a"]);
    assert_eq!(built.excluded.len(), 2);
    assert!(built.excluded.iter().all(|e| e.reason
        == ExclusionReason::Incomplete {
            reasons: vec![Reason::CrossLedgerCollision]
        }));
}

#[test]
fn the_filter_runs_first() {
    let records = vec![
        run("a").build(),
        run("b").outcome(RecordOutcome::Failed).build(),
    ];
    let built = Dataset::from_records(&records)
        .filter(|r| r.outcome().is_success())
        .build();
    assert_eq!(built.included, ["a"]);
    assert_eq!(built.excluded[0].reason, ExclusionReason::Filtered);
}

#[test]
fn exclusions_golden() {
    let exclusions: Vec<Exclusion> = serde_json::from_value(json!([
        {"run_id": "a", "reason": {"type": "filtered"}},
        {"run_id": "b", "reason": {"type": "incomplete",
            "reasons": ["prompt_identity_missing", "cross_ledger_collision"]}},
        {"run_id": "c", "reason": {"type": "needs_promotion", "sensitivity": "private"}}
    ]))
    .unwrap();
    check_golden(
        "dataset_exclusions",
        include_str!("golden/dataset_exclusions.json"),
        include_str!("golden/dataset_exclusions.trongo"),
        &exclusions,
    );
}
