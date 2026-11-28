//! Golden files for the host-protocol IRs (../TODO/-1133): open-design's
//! JSONL profile lines and the `HostRequest` a factory receives.
//! Same contract as `golden.rs`: JSON and TrongoScript fixtures that both
//! deserialize to the samples built here and round-trip.
//!
//! Regenerate with `UPDATE_GOLDEN=1 cargo test --test golden_host`, then
//! read the diff: the profile files are the wire contract.

use std::path::PathBuf;

use cosmos_llm_agent_core::host::profile::{
    ProfileCapabilities, ProfileCommand, ProfileFrame, ProfileLine, ResultStatus, WireError,
};
use cosmos_llm_agent_core::trongo::{from_trongo, to_trongo};
use cosmos_llm_agent_core::HostRequest;
use serde::{de::DeserializeOwned, Serialize};
use serde_json::json;

fn golden(name: &str, ext: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/golden")
        .join(format!("{name}.{ext}"))
}

fn check<T>(name: &str, samples: Vec<T>)
where
    T: Serialize + DeserializeOwned + PartialEq + std::fmt::Debug,
{
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        let j = serde_json::to_string_pretty(&samples).unwrap();
        std::fs::write(golden(name, "json"), format!("{j}\n")).unwrap();
        std::fs::write(golden(name, "trongo"), to_trongo(&samples).unwrap()).unwrap();
    }
    let json_src = std::fs::read_to_string(golden(name, "json")).unwrap();
    let from_json: Vec<T> = serde_json::from_str(&json_src).unwrap();
    assert_eq!(
        from_json, samples,
        "{name}: JSON fixture differs from the samples"
    );
    let again = serde_json::to_value(&from_json).unwrap();
    assert_eq!(
        again,
        serde_json::from_str::<serde_json::Value>(&json_src).unwrap()
    );
    let trongo_src = std::fs::read_to_string(golden(name, "trongo")).unwrap();
    let from_t: Vec<T> = from_trongo(&trongo_src).unwrap();
    assert_eq!(
        from_t, samples,
        "{name}: trongo fixture differs from the samples"
    );
    let dumped = to_trongo(&samples).unwrap();
    assert_eq!(
        dumped.trim(),
        trongo_src.trim(),
        "{name}: trongo golden is stale"
    );
}

#[test]
fn profile_commands() {
    let execute: ProfileCommand = serde_json::from_value(json!({
        "type": "execute", "request_id": "r1", "cwd": "/repo", "prompt": "make the logo",
        "resume_session_id": "s-1", "model": {"provider": "anthropic", "id": "claude-x"},
        "reasoning_effort": "high", "mcp_servers": []
    }))
    .unwrap();
    check(
        "profile_commands",
        vec![
            ProfileLine::new(execute),
            ProfileLine::new(ProfileCommand::Cancel {
                request_id: "r1".into(),
            }),
            ProfileLine::new(ProfileCommand::Probe),
        ],
    );
}

#[test]
fn profile_frames() {
    let caps = ProfileCapabilities::default();
    let rid = || "r1".to_owned();
    check(
        "profile_frames",
        vec![
            ProfileFrame::Probe {
                runtime: "open-design".into(),
                protocol_version: 1,
                plugin_version: "0.1.0".into(),
                capabilities: caps,
            },
            ProfileFrame::Ready {
                runtime: "open-design".into(),
                protocol_version: 1,
                plugin_version: "0.1.0".into(),
                capabilities: caps,
            },
            ProfileFrame::Session {
                request_id: rid(),
                session_id: "s-1".into(),
                resumed: false,
            },
            ProfileFrame::Thinking {
                request_id: rid(),
                content: "Planning".into(),
            },
            ProfileFrame::Text {
                request_id: rid(),
                content: "Done".into(),
            },
            ProfileFrame::ToolCall {
                request_id: rid(),
                call_id: "c1".into(),
                name: "read".into(),
                arguments: "{\"file_path\":\"a.rs\"}".into(),
            },
            ProfileFrame::ToolResult {
                request_id: rid(),
                call_id: "c1".into(),
                name: "read".into(),
                output: "fn main() {}".into(),
                is_error: false,
            },
            ProfileFrame::Usage {
                request_id: rid(),
                provider: "anthropic".into(),
                model: "claude-x".into(),
                input_tokens: 120,
                output_tokens: 30,
                cache_read_tokens: Some(100),
                cache_write_tokens: None,
            },
            ProfileFrame::Result {
                request_id: rid(),
                status: ResultStatus::Completed,
                session_id: "s-1".into(),
                output: Some("Done".into()),
                stop_reason: Some("finished".into()),
                resume_rejected: false,
                error: None,
            },
            ProfileFrame::Result {
                request_id: rid(),
                status: ResultStatus::Failed,
                session_id: "s-9".into(),
                output: None,
                stop_reason: None,
                resume_rejected: true,
                error: Some(WireError::new(
                    "DSH_PROFILE_RESUME_REJECTED",
                    "no such session: s-9",
                )),
            },
            ProfileFrame::ProtocolError {
                request_id: None,
                code: "DSH_PROFILE_INVALID_COMMAND".into(),
                message: "the host sent an invalid profile command".into(),
            },
        ]
        .into_iter()
        .map(ProfileLine::new)
        .collect(),
    );
}

#[test]
fn host_requests() {
    let mut full = HostRequest::new("/repo").resume("s-1").model("claude-x");
    full.provider = Some("anthropic".into());
    full.reasoning_effort = Some("high".into());
    full.mcp_servers = vec![json!({"name": "docs", "command": "docs-mcp", "args": []})];
    check("host_requests", vec![HostRequest::new("/repo"), full]);
}
