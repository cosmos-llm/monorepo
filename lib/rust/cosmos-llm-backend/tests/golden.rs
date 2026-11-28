//! Golden files for the IRs: each has a JSON and a TrongoScript form, and
//! both must load into the same value.
//!
//! Regenerate the `.trongo` files from the `.json` ones with
//! `UPDATE_GOLDEN=1 cargo test --test golden`.

#![cfg(feature = "trongo")]

use std::fmt::Debug;
use std::fs;
use std::path::PathBuf;

use cosmos_llm_backend::resume::RejectionSignal;
use cosmos_llm_backend::trongo::{from_trongo, to_trongo};
use cosmos_llm_backend::{
    plan, BackendSet, Detected, Invalidation, Invocation, PlanOptions, Posture, Registry,
    ResumeRecord, ResumeReport, ResumeVerdict, SteerRefused, Steering, ToolNameMap, Turn,
};
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;

fn path(rel: &str, ext: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(format!("{rel}.{ext}"))
}

/// JSON and trongo load to the same value, the value serializes back to the
/// JSON, and the trongo file is exactly the dump.
fn check<T>(rel: &str) -> T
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
    from_json
}

#[test]
fn builtin_backends() {
    let set: BackendSet = check("data/backends");
    assert_eq!(set.backends.len(), Registry::builtin().specs().len());
    // The trongo twin loads into the same registry.
    let mut reg = Registry::new();
    let report = reg
        .load_trongo(&fs::read_to_string(path("data/backends", "trongo")).unwrap())
        .unwrap();
    assert!(report.skipped.is_empty(), "{:?}", report.skipped);
    assert_eq!(reg, Registry::builtin());
}

#[test]
fn turn() {
    let t: Turn = check("tests/golden/turn");
    assert_eq!(t.posture, Posture::Unattended);
}

#[test]
fn detected() {
    let d: Detected = check("tests/golden/detected");
    assert!(d.has("partial_messages"));
}

#[test]
fn invocation() {
    let inv: Invocation = check("tests/golden/invocation");
    // The golden invocation is what the golden turn plans to.
    let reg = Registry::builtin();
    let turn: Turn = serde_json::from_str(include_str!("golden/turn.json")).unwrap();
    let detected: Detected = serde_json::from_str(include_str!("golden/detected.json")).unwrap();
    let planned = plan(
        reg.get("claude").unwrap(),
        &detected,
        &turn,
        &PlanOptions::default(),
    )
    .unwrap();
    assert_eq!(planned, inv);
}

#[test]
fn resume_record() {
    let r: ResumeRecord = check("tests/golden/resume_record");
    assert_eq!(r.last_message_id, Some(12));
}

#[test]
fn resume_report() {
    let r: ResumeReport = check("tests/golden/resume_report");
    assert_eq!(r.rejection, Some(RejectionSignal::Structured));
}

#[test]
fn resume_verdicts() {
    let v: Vec<ResumeVerdict> = check("tests/golden/resume_verdicts");
    assert_eq!(v[0], ResumeVerdict::Resume);
    assert_eq!(v[2].reasons(), [Invalidation::ResumeRejected]);
}

#[test]
fn steering() {
    let s: Vec<Steering> = check("tests/golden/steering");
    assert_eq!(s[1], Steering::StdinJsonl);
    let r: Vec<SteerRefused> = check("tests/golden/steer_refused");
    assert_eq!(r[0], SteerRefused::RuntimeUnsupported);
}

#[test]
fn tool_bundle_and_its_lowering() {
    use cosmos_llm_backend::mcp::{lower, McpLowering, ToolBundle};
    use cosmos_llm_backend::McpInjection;
    let b: ToolBundle = check("tests/golden/tool_bundle");
    assert!(b.mcp_servers[0].host);
    let l: McpLowering = check("tests/golden/mcp_lowering_claude");
    assert_eq!(lower(&b, McpInjection::ClaudeMcpJson).unwrap(), l);
}

#[test]
fn builtin_tool_names() {
    let map: ToolNameMap = check("data/tool_names");
    assert_eq!(map, ToolNameMap::builtin());
}

#[cfg(feature = "acp")]
mod acp {
    use super::check;
    use cosmos_llm_backend::acp::{AcpSettings, PermissionOutcome, PermissionRecord};
    use cosmos_llm_backend::{Invocation, PromptMethod};

    #[test]
    fn acp_settings() {
        let s: AcpSettings = check("tests/golden/acp_settings");
        assert_eq!(s, AcpSettings::default());
    }

    #[test]
    fn permission_record() {
        let r: PermissionRecord = check("tests/golden/permission_record");
        assert!(matches!(r.outcome, PermissionOutcome::Selected { .. }));
    }

    #[test]
    fn acp_invocation() {
        let inv: Invocation = check("tests/golden/invocation_acp");
        assert_eq!(inv.prompt_method, PromptMethod::Protocol);
        assert!(inv.protocol.is_some());
    }
}
