//! Golden fixtures: a recorded stream from each CLI, and the `AgentEvent`s
//! it must normalize to.
//!
//! `tests/fixtures/<backend>/<name>.jsonl` is the CLI's stdout; the matching
//! `<name>.events.json` is the expected event list. The backend's id picks
//! the stream format from the built-in specs. Regenerate the expected files
//! with `UPDATE_FIXTURES=1 cargo test --test fixtures` and review the diff;
//! `scripts/record-fixtures.sh` records fresh streams from installed CLIs.

use std::fs;
use std::path::{Path, PathBuf};

use cosmos_llm_backend::normalize::NormalizeOptions;
use cosmos_llm_backend::run::normalize_all;
use cosmos_llm_backend::Registry;
use cosmos_llm_tool::{AgentEvent, TurnStop};

fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures")
}

fn normalize(backend: &str, stream: &Path) -> Vec<AgentEvent> {
    let reg = Registry::builtin();
    let spec = reg
        .get(backend)
        .unwrap_or_else(|| panic!("no spec {backend}"));
    normalize_all(
        spec.stream_format,
        NormalizeOptions::new(backend),
        &fs::read(stream).unwrap(),
    )
    .unwrap()
}

fn fixtures() -> Vec<(String, PathBuf)> {
    let mut out = Vec::new();
    for dir in fs::read_dir(root()).unwrap() {
        let dir = dir.unwrap().path();
        let backend = dir.file_name().unwrap().to_string_lossy().into_owned();
        for f in fs::read_dir(&dir).unwrap() {
            let f = f.unwrap().path();
            if f.extension().is_some_and(|e| e == "jsonl") {
                out.push((backend.clone(), f));
            }
        }
    }
    out.sort();
    out
}

#[test]
fn every_fixture_normalizes_to_its_expected_events() {
    let all = fixtures();
    assert!(all.len() >= 6, "{all:?}");
    for (backend, stream) in all {
        let events = normalize(&backend, &stream);
        let expected_path = stream.with_extension("events.json");
        if std::env::var_os("UPDATE_FIXTURES").is_some() {
            let text = serde_json::to_string_pretty(&events).unwrap() + "\n";
            fs::write(&expected_path, text).unwrap();
        }
        let expected: Vec<AgentEvent> =
            serde_json::from_str(&fs::read_to_string(&expected_path).unwrap()).unwrap();
        assert_eq!(events, expected, "{}", stream.display());
    }
}

fn load(backend: &str, name: &str) -> Vec<AgentEvent> {
    normalize(backend, &root().join(backend).join(format!("{name}.jsonl")))
}

fn turn_ends(events: &[AgentEvent]) -> Vec<TurnStop> {
    events
        .iter()
        .filter_map(|e| match e {
            AgentEvent::TurnFinished { stop, .. } => Some(*stop),
            _ => None,
        })
        .collect()
}

#[test]
fn a_subagent_result_does_not_end_the_parent_turn() {
    let events = load("claude", "partial-tool-subagent");
    // Two parent turns: the tool-use one and the final one. The sub-agent's
    // end_turn and result frames add nothing.
    assert_eq!(turn_ends(&events), [TurnStop::ToolUse, TurnStop::EndTurn]);
    assert!(!events
        .iter()
        .any(|e| matches!(e, AgentEvent::TextDelta { text } if text.contains("sub-agent"))));
    // Usage comes before the last TurnFinished.
    let usage = events
        .iter()
        .position(|e| matches!(e, AgentEvent::Usage { .. }))
        .unwrap();
    let last_end = events
        .iter()
        .rposition(|e| matches!(e, AgentEvent::TurnFinished { .. }))
        .unwrap();
    assert!(usage < last_end);
}

#[test]
fn streamed_text_and_tools_are_not_repeated_by_the_wrapper() {
    let events = load("claude", "partial-tool-subagent");
    let texts: Vec<_> = events
        .iter()
        .filter_map(|e| match e {
            AgentEvent::TextDelta { text } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(texts, ["Writing it.", "Created hello.txt."]);
    let readies = events
        .iter()
        .filter(|e| matches!(e, AgentEvent::ToolCallReady { .. }))
        .count();
    assert_eq!(readies, 1);
    // The write's target path was announced once, mid-stream.
    let targets: Vec<_> = events
        .iter()
        .filter_map(|e| match e {
            AgentEvent::ToolCallTarget { path, .. } => Some(path.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(targets, ["/w/hello.txt"]);
}

#[test]
fn a_turn_with_no_stop_reason_ends_at_the_result() {
    let events = load("claude", "legacy-no-partial");
    assert_eq!(turn_ends(&events), [TurnStop::ToolUse, TurnStop::EndTurn]);
}
