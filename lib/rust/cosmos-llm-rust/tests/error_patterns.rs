//! The provider error pattern table: the JSON file is the source, and
//! `data/provider_error_patterns.trongo` is its TrongoScript view.
//!
//! Regenerate the view after editing the JSON with
//! `UPDATE_GOLDEN=1 cargo test --test error_patterns`.

#![cfg(feature = "trongo")]

use std::fs;
use std::path::PathBuf;

use cosmos_llm::failure::{ErrorPatternTable, PatternMatcher, PROVIDER_ERROR_PATTERNS_JSON};
use cosmos_llm::{from_trongo, to_trongo};

fn trongo_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("data/provider_error_patterns.trongo")
}

#[test]
fn trongo_view_matches_the_json_table() {
    let table = ErrorPatternTable::from_json(PROVIDER_ERROR_PATTERNS_JSON).unwrap();
    let dump = to_trongo(&table).unwrap();
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        fs::write(trongo_path(), &dump).unwrap();
    }

    let text = fs::read_to_string(trongo_path()).unwrap();
    let from_file: ErrorPatternTable = from_trongo(&text).unwrap();
    assert_eq!(from_file, table, "trongo view differs from the json table");
    assert_eq!(
        text, dump,
        "provider_error_patterns.trongo is stale; rerun with UPDATE_GOLDEN=1"
    );
}

#[test]
fn trongo_view_compiles_to_the_same_matcher() {
    let text = fs::read_to_string(trongo_path()).unwrap();
    let table: ErrorPatternTable = from_trongo(&text).unwrap();
    let matcher = PatternMatcher::new(table).unwrap();
    let rule = matcher.classify("n_keep >= n_ctx").unwrap();
    assert_eq!(rule.id, "context_length");
}
