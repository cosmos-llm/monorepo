//! Golden files for the IRs: each has a JSON and a TrongoScript form, and
//! both must load into the same value.
//!
//! Regenerate both from the fixtures here with
//! `UPDATE_GOLDEN=1 cargo test --test golden`.

#![cfg(feature = "trongo")]

use std::fmt::Debug;
use std::fs;
use std::path::PathBuf;

use cosmos_llm_memory::trongo::{from_trongo, to_trongo};
use cosmos_llm_memory::{
    MemoryConfig, MemoryEntry, MemoryIndex, MemoryKind, MemorySnapshot, MemorySource, RenderOptions,
};
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;

fn path(rel: &str, ext: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(format!("tests/golden/{rel}.{ext}"))
}

/// Writes both goldens from `value` under `UPDATE_GOLDEN`. Then: the JSON
/// holds `value` and serializes back to itself, the trongo file loads to the
/// same value, and it is exactly the dump.
fn check<T>(rel: &str, value: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        let json = serde_json::to_string_pretty(value).unwrap() + "\n";
        fs::write(path(rel, "json"), json).unwrap();
        fs::write(path(rel, "trongo"), to_trongo(value).unwrap()).unwrap();
    }
    let json: Value =
        serde_json::from_str(&fs::read_to_string(path(rel, "json")).unwrap()).unwrap();
    let from_json: T = serde_json::from_value(json.clone()).unwrap();
    assert_eq!(&from_json, value, "{rel}: golden differs from the fixture");
    assert_eq!(
        serde_json::to_value(&from_json).unwrap(),
        json,
        "{rel}: json round trip"
    );

    let trongo_text = fs::read_to_string(path(rel, "trongo")).unwrap();
    let from_file: T = from_trongo(&trongo_text).unwrap();
    assert_eq!(from_json, from_file, "{rel}: trongo file differs from json");
    assert_eq!(
        trongo_text,
        to_trongo(&from_json).unwrap(),
        "{rel}: trongo file is stale; rerun with UPDATE_GOLDEN=1"
    );
}

fn entries() -> Vec<MemoryEntry> {
    let tabs = MemoryEntry::new(
        MemoryKind::Feedback,
        "Tabs, not spaces",
        "Indent with tabs.",
    )
    .with_description("indentation preference")
    .with_source(MemorySource::Llm)
    .touched(std::time::UNIX_EPOCH + std::time::Duration::from_millis(1_795_789_845_123));
    let claude = MemoryEntry::from_markdown(
        "staging-dashboard",
        include_str!("fixtures/claude_code/staging-dashboard.md"),
    )
    .unwrap();
    vec![tabs, claude]
}

#[test]
fn memory_entry() {
    check("memory_entry", &entries());
}

#[test]
fn memory_index() {
    check(
        "memory_index",
        &MemoryIndex::new(["feedback_tabs_not_spaces", "staging-dashboard"]),
    );
}

#[test]
fn memory_config() {
    check("memory_config", &MemoryConfig::default());
}

#[test]
fn render_options() {
    check(
        "render_options",
        &RenderOptions::with_order([MemoryKind::Profile, MemoryKind::Feedback, MemoryKind::Rule]),
    );
}

#[test]
fn memory_snapshot() {
    let mut snap = MemorySnapshot::new(entries(), MemoryIndex::new(["staging-dashboard"]));
    snap.warnings
        .push("weird.md: skipped, unknown type 'mood'".into());
    check("memory_snapshot", &snap);
}
