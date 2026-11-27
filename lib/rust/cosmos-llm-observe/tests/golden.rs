//! Golden files for the IRs: each has a JSON and a TrongoScript form, and
//! both must load into the same value.
//!
//! Regenerate the `.trongo` files from the `.json` ones with
//! `UPDATE_GOLDEN=1 cargo test --test golden`.

#![cfg(feature = "trongo")]

use std::fmt::Debug;
use std::fs;
use std::path::PathBuf;

use cosmos_llm_observe::trongo::{from_trongo, to_trongo};
use cosmos_llm_observe::{PayloadPolicy, RuleSet};
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;

fn path(rel: &str, ext: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(format!("{rel}.{ext}"))
}

/// JSON and trongo load to the same value, the value serializes back to the
/// JSON, and the trongo file is exactly the dump.
fn check<T>(rel: &str)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    let json: Value =
        serde_json::from_str(&fs::read_to_string(path(rel, "json")).unwrap()).unwrap();
    let from_json: T = serde_json::from_value(json.clone()).unwrap();
    assert_eq!(
        serde_json::to_value(&from_json).unwrap(),
        json,
        "{rel}: json round trip"
    );

    let dump = to_trongo(&from_json).unwrap();
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        fs::write(path(rel, "trongo"), &dump).unwrap();
    }
    let trongo_text = fs::read_to_string(path(rel, "trongo")).unwrap();
    let from_file: T = from_trongo(&trongo_text).unwrap();
    assert_eq!(from_json, from_file, "{rel}: trongo file differs from json");
    assert_eq!(
        trongo_text, dump,
        "{rel}: trongo file is stale; rerun with UPDATE_GOLDEN=1"
    );
}

#[test]
fn builtin_rules() {
    check::<RuleSet>("data/redaction_rules");
}

#[test]
fn payload_policy() {
    check::<PayloadPolicy>("tests/golden/payload_policy");
    let golden: PayloadPolicy =
        serde_json::from_str(include_str!("golden/payload_policy.json")).unwrap();
    assert_eq!(golden, PayloadPolicy::builtin());
}
