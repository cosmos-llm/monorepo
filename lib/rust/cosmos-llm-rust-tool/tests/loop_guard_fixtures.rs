//! The shared loop-guard fixture, also read by the Ruby `cosmos-llm-tool`
//! gem, so both guards fire on the same observations.

use cosmos_llm_tool::loop_guard::{CallObservation, CallSignature, LoopDetection};
use cosmos_llm_tool::{LoopGuard, LoopPolicy, ToolEffect};
use serde_json::Value;

fn fixture() -> Value {
    serde_json::from_str(include_str!("fixtures/loop_guard.json")).unwrap()
}

#[test]
fn signatures_match() {
    let f = fixture();
    assert_eq!(f["v"], 1);
    for case in f["signatures"].as_array().unwrap() {
        let tool = case["tool"].as_str().unwrap();
        let sig = CallSignature::of(tool, &case["input"]);
        assert_eq!(sig.key, case["key"].as_str().unwrap(), "{case}");
        assert_eq!(sig.display, case["display"].as_str().unwrap(), "{case}");
    }
}

#[test]
fn scenarios_fire_as_expected() {
    for scenario in fixture()["scenarios"].as_array().unwrap() {
        let name = scenario["name"].as_str().unwrap();
        let policy: LoopPolicy = serde_json::from_value(scenario["policy"].clone()).unwrap();
        let mut guard = LoopGuard::new(policy);
        let mut fired = Vec::new();
        let mut at = 0;
        for call in scenario["calls"].as_array().unwrap() {
            let effect: ToolEffect = serde_json::from_value(call["effect"].clone()).unwrap();
            let obs = CallObservation::new(
                call["tool"].as_str().unwrap(),
                &call["input"],
                effect,
                call["failed"].as_bool().unwrap(),
            );
            for _ in 0..call.get("times").and_then(Value::as_u64).unwrap_or(1) {
                at += 1;
                if let Some(d) = guard.observe(&obs) {
                    fired.push((at, d));
                }
            }
        }
        let expected: Vec<(u64, LoopDetection)> = scenario["expect"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| {
                (
                    e["at"].as_u64().unwrap(),
                    serde_json::from_value(e["detection"].clone()).unwrap(),
                )
            })
            .collect();
        assert_eq!(fired, expected, "{name}");
    }
}

// Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
