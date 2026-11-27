//! The shared `classify_run` fixture, also read by the Ruby `cosmos-llm-tool`
//! gem, so both classifiers give the same verdict.
//!
//! The expected verdicts are what this crate produces. After a deliberate
//! change, regenerate them with
//! `UPDATE_FIXTURES=1 cargo test --features agent --test run_failure_fixtures`
//! and review the diff.

#![cfg(feature = "agent")]

use std::path::PathBuf;
use std::time::Duration;

use cosmos_llm::CosmosError;
use cosmos_llm_tool::failure::classify_run;
use cosmos_llm_tool::AgentEvent;
use serde_json::Value;

fn path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run_failure.json")
}

fn error(spec: &Value) -> Option<CosmosError> {
    if spec.is_null() {
        return None;
    }
    let provider = "openai".to_owned();
    let message = spec["message"].as_str().unwrap_or_default().to_owned();
    let err = match spec["variant"].as_str().unwrap() {
        "api" => CosmosError::Api { provider, message },
        "rate_limit" => CosmosError::RateLimit {
            provider,
            message,
            retry_after: None,
        },
        "authentication" => CosmosError::Authentication { provider, message },
        "invalid_request" => CosmosError::InvalidRequest {
            provider,
            message,
            param: None,
        },
        "resource_not_found" => CosmosError::ResourceNotFound {
            provider,
            resource: message,
        },
        "timeout" => CosmosError::Timeout {
            provider,
            elapsed: Duration::from_secs(60),
        },
        "server" => CosmosError::Server {
            provider,
            status: u16::try_from(spec["status"].as_u64().unwrap()).unwrap(),
            message,
        },
        "configuration" => CosmosError::Configuration { provider, message },
        "model_not_found" => CosmosError::ModelNotFound {
            provider,
            model: message,
        },
        "insufficient_quota" => CosmosError::InsufficientQuota { provider, message },
        "invalid_response" => CosmosError::InvalidResponse { provider, message },
        "streaming" => CosmosError::Streaming { provider, message },
        other => panic!("fixture names an unsupported variant {other}"),
    };
    Some(err)
}

#[test]
fn cases_classify_as_expected() {
    let mut fixture: Value =
        serde_json::from_str(&std::fs::read_to_string(path()).unwrap()).unwrap();
    assert_eq!(fixture["v"], 1);
    let update = std::env::var_os("UPDATE_FIXTURES").is_some();
    let mut wrong = Vec::new();
    for case in fixture["cases"].as_array_mut().unwrap() {
        let events: Vec<AgentEvent> = serde_json::from_value(case["events"].clone()).unwrap();
        let err = error(&case["error"]);
        let mut got = serde_json::to_value(classify_run(&events, err.as_ref())).unwrap();
        got.as_object_mut().unwrap().remove("detail");
        if update {
            case["expect"] = got;
        } else if case["expect"] != got {
            wrong.push(format!(
                "{}:\n  got      {got}\n  expected {}",
                case["name"], case["expect"]
            ));
        }
    }
    if update {
        let text = serde_json::to_string_pretty(&fixture).unwrap() + "\n";
        std::fs::write(path(), text).unwrap();
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

// Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
