//! Runs `tests/fixtures/redaction.json`: sample inputs and the output and
//! counts the built-in rules must produce. The file is shared with the Ruby
//! gem, so both implementations agree case by case.

use std::collections::BTreeMap;

use cosmos_llm_observe::{RedactionCounts, Redactor, RuleSet};
use serde::Deserialize;

#[derive(Deserialize)]
struct Fixtures {
    v: u32,
    rules_version: String,
    cases: Vec<Case>,
}

#[derive(Deserialize)]
struct Case {
    name: String,
    #[serde(default)]
    mode: Mode,
    input: String,
    output: String,
    counts: BTreeMap<String, usize>,
}

#[derive(Deserialize, Default, Clone, Copy)]
#[serde(rename_all = "snake_case")]
enum Mode {
    #[default]
    Redact,
    Mask,
}

fn run(r: &Redactor, mode: Mode, text: &str) -> (String, RedactionCounts) {
    match mode {
        Mode::Redact => r.redact(text),
        Mode::Mask => r.mask(text),
    }
}

#[test]
fn every_fixture_matches_and_is_idempotent() {
    let fixtures: Fixtures = serde_json::from_str(include_str!("fixtures/redaction.json")).unwrap();
    assert_eq!(fixtures.v, 1);
    let r = Redactor::builtin();
    assert_eq!(
        fixtures.rules_version, r.version,
        "fixtures were written for another rules version"
    );

    let mut failures = Vec::new();
    for case in &fixtures.cases {
        let (out, counts) = run(&r, case.mode, &case.input);
        if out != case.output || counts != case.counts {
            failures.push(format!(
                "{}:\n  got      {out:?} {counts:?}\n  expected {:?} {:?}",
                case.name, case.output, case.counts
            ));
            continue;
        }
        let (again, again_counts) = run(&r, case.mode, &out);
        if again != out || !again_counts.is_empty() {
            failures.push(format!(
                "{}: not idempotent: {again:?} {again_counts:?}",
                case.name
            ));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn rules_file_round_trips_through_serde() {
    let set = RuleSet::builtin();
    let json: serde_json::Value = serde_json::from_str(RuleSet::BUILTIN_JSON).unwrap();
    assert_eq!(serde_json::to_value(&set).unwrap(), json);
}
