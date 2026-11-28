//! [`OpenRouterVideoBackend`]: OpenRouter's async video API. Behind the
//! `media-openrouter` feature.
//!
//! The flow is `POST {base}/videos` → `{id, polling_url, status}`, then
//! `GET polling_url` until `status` is `completed` (with `unsigned_urls`) or
//! `failed`/`expired`/`cancelled`, then a plain `GET` of each URL. The API
//! key goes on the submit, and on a poll or download only when that URL is
//! on the API's own origin ([`attach_auth`]): `unsigned_urls` are usually a
//! CDN. OpenRouter has no cancel call, so `cancel` fails with
//! [`codes::UNSUPPORTED`].

use std::time::Duration;

use reqwest::header::{HeaderMap, CONTENT_TYPE, RETRY_AFTER};
use serde_json::{json, Map, Value};

use super::capability::MediaRequest;
use super::error::{codes, MediaError};
use super::job::{Job, JobStatus, MediaOutput};
use super::runner::{attach_auth, Download, JobBackend, PollUpdate};

const DEFAULT_BASE_URL: &str = "https://openrouter.ai/api/v1";

/// OpenRouter's video generation API as a [`JobBackend`].
#[derive(Debug, Clone)]
pub struct OpenRouterVideoBackend {
    http: reqwest::Client,
    api_key: String,
    base_url: String,
}

impl OpenRouterVideoBackend {
    /// A backend at `https://openrouter.ai/api/v1`.
    pub fn new(api_key: impl Into<String>) -> Self {
        Self::with_base_url(api_key, DEFAULT_BASE_URL)
    }

    /// A backend at another API root (a proxy, or a mock server in tests).
    pub fn with_base_url(api_key: impl Into<String>, base_url: impl Into<String>) -> Self {
        Self {
            http: reqwest::Client::new(),
            api_key: api_key.into(),
            base_url: base_url.into().trim_end_matches('/').to_owned(),
        }
    }

    fn get(&self, url: &str) -> reqwest::RequestBuilder {
        let req = self.http.get(url);
        if attach_auth(url, Some(&self.base_url)) {
            req.bearer_auth(&self.api_key)
        } else {
            req
        }
    }
}

/// The wire body for a snapped request.
fn body(request: &MediaRequest) -> Value {
    let mut body = Map::new();
    body.insert("model".into(), json!(request.model));
    body.insert("prompt".into(), json!(request.prompt));
    if let Some(d) = request.duration_s {
        body.insert("duration".into(), json!(d));
    }
    for (key, value) in [
        ("resolution", &request.resolution),
        ("aspect_ratio", &request.aspect_ratio),
        ("size", &request.size),
    ] {
        if let Some(v) = value {
            body.insert(key.into(), json!(v));
        }
    }
    if !request.frame_images.is_empty() {
        let frames: Vec<Value> = request
            .frame_images
            .iter()
            .map(|f| {
                json!({
                    "type": "image_url",
                    "image_url": {"url": f.url},
                    "frame_type": f.frame_type,
                })
            })
            .collect();
        body.insert("frame_images".into(), Value::Array(frames));
    }
    for (key, value) in &request.params {
        body.entry(key.clone()).or_insert_with(|| value.clone());
    }
    Value::Object(body)
}

fn status_of(raw: &str) -> JobStatus {
    match raw.trim().to_ascii_lowercase().as_str() {
        "pending" | "queued" | "submitted" => JobStatus::Queued,
        "completed" | "succeeded" | "success" | "done" => JobStatus::Done,
        "failed" | "error" | "expired" => JobStatus::Failed,
        "cancelled" | "canceled" => JobStatus::Cancelled,
        // in_progress, processing, running, and anything new: still going.
        _ => JobStatus::Running,
    }
}

fn retry_after(headers: &HeaderMap) -> Option<Duration> {
    headers
        .get(RETRY_AFTER)?
        .to_str()
        .ok()?
        .trim()
        .parse::<u64>()
        .ok()
        .map(Duration::from_secs)
}

async fn read_json(
    what: &str,
    response: reqwest::Response,
) -> Result<(Value, HeaderMap), MediaError> {
    let status = response.status();
    let headers = response.headers().clone();
    let text = response
        .text()
        .await
        .map_err(|e| MediaError::transport(what, e, what != "submit"))?;
    if !status.is_success() {
        return Err(MediaError::from_status(
            what,
            status.as_u16(),
            &text,
            retry_after(&headers),
        ));
    }
    let value = serde_json::from_str(&text).map_err(|e| MediaError::invalid_response(what, e))?;
    Ok((value, headers))
}

fn error_text(value: &Value) -> Option<String> {
    match &value["error"] {
        Value::String(s) => Some(s.clone()),
        Value::Object(o) => o
            .get("message")
            .and_then(Value::as_str)
            .map(str::to_owned)
            .or_else(|| Some(Value::Object(o.clone()).to_string())),
        _ => value["failure_reason"].as_str().map(str::to_owned),
    }
}

impl JobBackend for OpenRouterVideoBackend {
    fn provider(&self) -> &str {
        "openrouter"
    }

    fn base_url(&self) -> Option<&str> {
        Some(&self.base_url)
    }

    async fn submit(&self, request: &MediaRequest) -> Result<Job, MediaError> {
        let response = self
            .http
            .post(format!("{}/videos", self.base_url))
            .bearer_auth(&self.api_key)
            .json(&body(request))
            .send()
            .await
            .map_err(|e| MediaError::transport("submit", e, false))?;
        let (value, _) = read_json("submit", response).await?;
        let id = value["id"]
            .as_str()
            .ok_or_else(|| MediaError::invalid_response("submit", "no job id"))?;
        let poll_url = value["polling_url"]
            .as_str()
            .map_or_else(|| format!("{}/videos/{id}", self.base_url), str::to_owned);
        let raw = value["status"].as_str().unwrap_or("pending");
        let mut job = Job::new(id, "openrouter", &request.model, request.kind)
            .with_status(status_of(raw))
            .with_poll_url(poll_url);
        job.provider_status = Some(raw.to_owned());
        Ok(job)
    }

    async fn poll(&self, job: &Job) -> Result<PollUpdate, MediaError> {
        let url = job
            .poll_url
            .clone()
            .unwrap_or_else(|| format!("{}/videos/{}", self.base_url, job.id));
        let response = self
            .get(&url)
            .send()
            .await
            .map_err(|e| MediaError::transport("poll", e, true))?;
        let (value, headers) = read_json("poll", response).await?;
        let mut job = job.clone();
        let raw = value["status"].as_str().unwrap_or_default();
        job.status = status_of(raw);
        job.provider_status = Some(raw.to_owned());
        if let Some(p) = value["progress"].as_f64() {
            job.progress = Some(if p > 1.0 { p / 100.0 } else { p }.clamp(0.0, 1.0));
        }
        if let Some(urls) = value["unsigned_urls"].as_array() {
            job.outputs = urls
                .iter()
                .filter_map(Value::as_str)
                .map(MediaOutput::new)
                .collect();
        }
        if job.status == JobStatus::Failed {
            let mut err = MediaError::new(
                codes::JOB_FAILED,
                format!("openrouter video job {} {raw}", job.id),
            )
            .with_job(job.id.clone());
            if let Some(text) = error_text(&value) {
                err = err.with_provider_message(&text);
            }
            job.error = Some(err);
        }
        let update = PollUpdate::new(job);
        Ok(match retry_after(&headers) {
            Some(d) => update.with_retry_after_ms(u64::try_from(d.as_millis()).unwrap_or(u64::MAX)),
            None => update,
        })
    }

    async fn cancel(&self, job: &Job) -> Result<Job, MediaError> {
        Err(MediaError::new(
            codes::UNSUPPORTED,
            "openrouter has no call to cancel a video job",
        )
        .with_job(job.id.clone())
        .with_retryable(false))
    }

    async fn download(&self, output: &MediaOutput) -> Result<Download, MediaError> {
        let response = self
            .get(&output.url)
            .send()
            .await
            .map_err(|e| MediaError::transport("download", e, true))?;
        let status = response.status();
        let headers = response.headers().clone();
        let mime = headers
            .get(CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .map(str::to_owned)
            .or_else(|| output.mime.clone());
        let bytes = response
            .bytes()
            .await
            .map_err(|e| MediaError::transport("download", e, true))?;
        if !status.is_success() {
            return Err(MediaError::from_status(
                "download",
                status.as_u16(),
                &String::from_utf8_lossy(&bytes),
                retry_after(&headers),
            ));
        }
        Ok(Download::new(bytes.to_vec(), mime))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::{FrameImage, MediaKind};

    #[test]
    fn the_body_carries_snapped_fields_and_frames() {
        let req = MediaRequest::new("bytedance/seedance-2.0", MediaKind::Video, "p")
            .with_duration(5)
            .with_resolution("720p")
            .with_frame_image(FrameImage::new("first_frame", "data:image/png;base64,AA"))
            .with_param("seed", 3)
            .with_param("model", "ignored");
        let b = body(&req);
        assert_eq!(b["duration"], json!(5));
        assert_eq!(b["frame_images"][0]["frame_type"], json!("first_frame"));
        assert_eq!(b["seed"], json!(3));
        // A passthrough parameter never overrides a first-class field.
        assert_eq!(b["model"], json!("bytedance/seedance-2.0"));
        assert!(b.get("size").is_none());
    }

    #[test]
    fn statuses_map_and_unknown_ones_count_as_running() {
        assert_eq!(status_of("pending"), JobStatus::Queued);
        assert_eq!(status_of("in_progress"), JobStatus::Running);
        assert_eq!(status_of("COMPLETED"), JobStatus::Done);
        assert_eq!(status_of("expired"), JobStatus::Failed);
        assert_eq!(status_of("rendering-frames"), JobStatus::Running);
    }
}
