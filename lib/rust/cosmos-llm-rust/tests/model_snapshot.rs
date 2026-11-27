//! `data/models.json` is the model snapshot the Ruby client's
//! `ModelRegistry` reads (built from models.dev by its `rake models:refresh`).
//! Its entries are `ModelInfo` values; the extra fields the Ruby side keeps
//! (family, modalities, ...) are ignored here. This test keeps the file
//! loadable by the Rust type.

use std::fs;
use std::path::PathBuf;

use cosmos_llm::ModelInfo;
use serde::Deserialize;

#[derive(Deserialize)]
struct Snapshot {
    v: u32,
    models: Vec<ModelInfo>,
}

fn snapshot() -> Snapshot {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("data/models.json");
    serde_json::from_str(&fs::read_to_string(path).unwrap()).unwrap()
}

#[test]
fn the_shared_snapshot_loads_as_model_info() {
    let snapshot = snapshot();
    assert_eq!(snapshot.v, 1);
    assert!(snapshot.models.len() > 100);
    assert!(snapshot
        .models
        .iter()
        .all(|m| !m.id.is_empty() && !m.provider.is_empty()));
}

#[test]
fn snapshot_entries_carry_limits_and_prices() {
    let snapshot = snapshot();
    let priced = snapshot
        .models
        .iter()
        .find(|m| m.provider == "anthropic" && m.pricing.is_some() && m.context_window.is_some())
        .expect("an anthropic entry with a window and prices");
    assert!(priced.supports_tools);
    assert!(priced.pricing.as_ref().unwrap().output > 0.0);
}
