//! The shared shell-effect fixture, also read by the Ruby `cosmos-llm-tool`
//! gem, so both languages classify commands alike.

use cosmos_llm_coding_tools::shell::command_effect;
use cosmos_llm_tool::ToolEffect;
use serde_json::Value;

#[test]
fn shared_fixture_classifies_alike() {
    let fixture: Value = serde_json::from_str(include_str!("fixtures/shell_effect.json")).unwrap();
    assert_eq!(fixture["v"], 1);
    let mut wrong = Vec::new();
    for (key, want) in [
        ("read_only", ToolEffect::ReadOnly),
        ("unknown", ToolEffect::Unknown),
    ] {
        for cmd in fixture[key].as_array().unwrap() {
            let cmd = cmd.as_str().unwrap();
            let got = command_effect(cmd);
            if got != want {
                wrong.push(format!("{cmd:?}: got {got:?}, want {want:?}"));
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

// Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
