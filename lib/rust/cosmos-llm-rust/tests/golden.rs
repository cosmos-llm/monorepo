//! Golden files for the IR types: each has a JSON and a TrongoScript form
//! under `tests/golden/`, and both must load into the same value.
//!
//! Regenerate the `.trongo` files from the `.json` ones with
//! `UPDATE_GOLDEN=1 cargo test --test golden`.

#![cfg(feature = "trongo")]

use std::fmt::Debug;
use std::fs;
use std::path::PathBuf;

use cosmos_llm::{
    from_trongo, to_trongo, CompletionRequest, Message, ModelInfo, Reasoning, StreamChunk, Usage,
};
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;

fn path(name: &str, ext: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/golden")
        .join(format!("{name}.{ext}"))
}

/// Checks one fixture: JSON and trongo load to the same value, the value
/// serializes back to the JSON, and the trongo file is exactly the dump.
fn check<T>(name: &str)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    let json_text = fs::read_to_string(path(name, "json")).unwrap();
    let json: Value = serde_json::from_str(&json_text).unwrap();
    let from_json: T = serde_json::from_value(json.clone()).unwrap();

    // The serde shape is the contract: serializing gives the fixture back.
    assert_eq!(
        serde_json::to_value(&from_json).unwrap(),
        json,
        "{name}: json round trip"
    );

    let dump = to_trongo(&from_json).unwrap();
    if std::env::var_os("UPDATE_GOLDEN").is_some() {
        fs::write(path(name, "trongo"), &dump).unwrap();
    }

    let trongo_text = fs::read_to_string(path(name, "trongo")).unwrap();
    let from_trongo_file: T = from_trongo(&trongo_text).unwrap();
    assert_eq!(
        from_json, from_trongo_file,
        "{name}: trongo file differs from json"
    );
    assert_eq!(
        trongo_text, dump,
        "{name}: trongo file is stale; rerun with UPDATE_GOLDEN=1"
    );

    let reloaded: T = from_trongo(&dump).unwrap();
    assert_eq!(from_json, reloaded, "{name}: dump does not round trip");
}

#[test]
fn message_with_every_block_kind() {
    check::<Message>("message_blocks");
}

#[test]
fn message_with_a_tool_result() {
    check::<Message>("message_tool_result");
}

#[test]
fn stream_chunk_with_thinking() {
    check::<StreamChunk>("stream_chunk_thinking");
}

#[test]
fn reasoning_effort_and_budget() {
    check::<Reasoning>("reasoning");
    check::<Reasoning>("reasoning_budget");
}

#[test]
fn model_info() {
    check::<ModelInfo>("model_info");
}

#[test]
fn health_marks() {
    check::<Vec<cosmos_llm::HealthMark>>("health_marks");
}

#[test]
fn egress_policy_and_denial() {
    check::<cosmos_llm::EgressPolicy>("egress_policy");
    check::<cosmos_llm::EgressDenial>("egress_denial");
}

#[test]
fn usage_with_provenance() {
    check::<Vec<Usage>>("usage_provenance");
}

#[test]
fn completion_request() {
    check::<CompletionRequestEq>("completion_request");
}

#[test]
fn stream_chunk_with_a_warning_and_markers() {
    check::<StreamChunk>("stream_chunk_filtered");
}

#[test]
fn marker_protocol() {
    check::<cosmos_llm::MarkerProtocol>("marker_protocol");
}

/// `CompletionRequest` holds a cancellation token, which has no equality, so
/// compare through its serialized form.
#[derive(Debug, Serialize, serde::Deserialize)]
#[serde(transparent)]
struct CompletionRequestEq(CompletionRequest);

impl PartialEq for CompletionRequestEq {
    fn eq(&self, other: &Self) -> bool {
        serde_json::to_value(&self.0).unwrap() == serde_json::to_value(&other.0).unwrap()
    }
}

#[test]
fn media_capability_and_model_info_with_media() {
    check::<cosmos_llm::media::MediaCapability>("media_capability");
    check::<ModelInfo>("model_info_media");
}

#[test]
fn media_snapped_request() {
    use cosmos_llm::media::{FrameImage, MediaCapability, MediaKind, MediaRequest, Snapped};

    check::<Snapped>("media_snapped");
    // The fixture is what snapping really produces.
    let cap: MediaCapability =
        serde_json::from_str(&fs::read_to_string(path("media_capability", "json")).unwrap())
            .unwrap();
    let asked = MediaRequest::new(
        "wan-2.5",
        MediaKind::Video,
        "A heron lands on a wooden pier at dusk",
    )
    .with_duration(7)
    .with_size("1280x720")
    .with_frame_image(FrameImage::new(
        "first_frame",
        "https://example.com/first.png",
    ))
    .with_param("seed", 7)
    .with_param("style", "noir");
    let fixture: Snapped =
        serde_json::from_str(&fs::read_to_string(path("media_snapped", "json")).unwrap()).unwrap();
    assert_eq!(asked.snap(&cap), fixture);
}

#[test]
fn media_job_error_and_wait_options() {
    check::<cosmos_llm::media::Job>("media_job");
    check::<cosmos_llm::media::MediaError>("media_error_timeout");
    check::<cosmos_llm::media::WaitOptions>("wait_options");
}

#[test]
fn prompt_template() {
    check::<cosmos_llm::media::PromptTemplate>("prompt_template");
}
