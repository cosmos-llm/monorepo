//! `MediaClient` over the scripted `FakeJobBackend`, on a paused clock.

#![cfg(feature = "media")]

use std::time::Duration;

use cosmos_llm::media::{
    codes, FakeJobBackend, FakeStep, JobProgress, JobStatus, MediaCapability, MediaClient,
    MediaError, MediaKind, MediaOutput, MediaRequest, NextStep, WaitOptions,
};
use cosmos_llm::{CancellationToken, EgressPolicy, EgressRoute};
use retry_policy::{Jitter, RetryPolicy};
use tokio::time::Instant;

const BASE: &str = "https://media.fake/v1";

fn request() -> MediaRequest {
    MediaRequest::new(
        "wan-2.5",
        MediaKind::Video,
        "A heron lands on a wooden pier",
    )
}

fn media_client(fake: FakeJobBackend) -> MediaClient<FakeJobBackend> {
    MediaClient::new(fake).with_retry_policy(
        RetryPolicy::new()
            .max_attempts(3)
            .initial_backoff(Duration::from_secs(1))
            .jitter(Jitter::None),
    )
}

fn every(secs: u64) -> WaitOptions {
    WaitOptions::new().poll_interval(Duration::from_secs(secs))
}

#[tokio::test(start_paused = true)]
async fn submit_snaps_and_reports_then_wait_and_download_finish() {
    let fake = FakeJobBackend::new("fake", BASE)
        .then(FakeStep::progress(0.25))
        .then(FakeStep::Done(vec![MediaOutput::new(
            "https://cdn.other.example/clip.mp4",
        )
        .with_mime("video/mp4")]))
        .with_asset("https://cdn.other.example/clip.mp4", b"mp4".to_vec());
    let client = media_client(fake);
    let cap = MediaCapability::new(MediaKind::Video).with_durations([5, 10]);

    let submitted = client
        .submit(&request().with_duration(7), Some(&cap))
        .await
        .unwrap();
    assert_eq!(submitted.request.duration_s, Some(5));
    assert_eq!(submitted.adjustments.len(), 1);
    assert_eq!(client.backend().submits()[0].duration_s, Some(5));

    let start = Instant::now();
    let mut lines = Vec::<JobProgress>::new();
    let job = client
        .wait(submitted.job, &every(5), |p| lines.push(p.clone()))
        .await
        .unwrap();
    assert_eq!(job.status, JobStatus::Done);
    assert_eq!(start.elapsed(), Duration::from_secs(10));
    assert_eq!(lines.len(), 3);
    assert_eq!(
        lines[0].elapsed_ms, 0,
        "the first line goes out before any poll"
    );
    assert!(lines[0].line.contains("accepted"));
    assert_eq!(lines[1].progress, Some(0.25));

    let files = client.download_all(&job).await.unwrap();
    assert_eq!(files[0].bytes, b"mp4");
    assert_eq!(files[0].mime.as_deref(), Some("video/mp4"));
}

#[tokio::test(start_paused = true)]
async fn waiting_past_the_ceiling_names_elapsed_time_last_status_and_setting() {
    let client = media_client(FakeJobBackend::new("fake", BASE));
    let job = client.submit(&request(), None).await.unwrap().job;
    let options = every(5)
        .ceiling(Duration::from_secs(60))
        .setting("media.openrouter.poll_ceiling_ms");

    let start = Instant::now();
    let err = client.wait(job, &options, |_| {}).await.unwrap_err();
    assert_eq!(start.elapsed(), Duration::from_secs(60));
    assert_eq!(err.code, codes::POLL_TIMEOUT);
    let t = err.timeout.as_ref().unwrap();
    assert_eq!(t.elapsed_ms, 60_000);
    assert_eq!(t.ceiling_ms, 60_000);
    assert_eq!(t.last_status, JobStatus::Running);
    let text = err.to_string();
    assert!(text.contains("after 60s"), "{text}");
    assert!(text.contains("last status: running"), "{text}");
    assert!(text.contains("ceiling 60s"), "{text}");
    assert!(
        text.contains("raise media.openrouter.poll_ceiling_ms"),
        "{text}"
    );
    assert_eq!(err.next_step, Some(NextStep::RetryLater));
    assert_eq!(client.backend().polls(), 12);
}

#[tokio::test(start_paused = true)]
async fn a_hung_poll_is_cut_off_at_the_ceiling() {
    let client = media_client(FakeJobBackend::new("fake", BASE).then(FakeStep::Hang));
    let job = client.submit(&request(), None).await.unwrap().job;
    let start = Instant::now();
    let err = client
        .wait(job, &every(5).ceiling(Duration::from_secs(30)), |_| {})
        .await
        .unwrap_err();
    assert_eq!(err.code, codes::POLL_TIMEOUT);
    assert_eq!(start.elapsed(), Duration::from_secs(30));
    assert_eq!(err.timeout.unwrap().last_status, JobStatus::Queued);
}

#[tokio::test(start_paused = true)]
async fn polling_follows_retry_after() {
    let fake = FakeJobBackend::new("fake", BASE)
        .then(FakeStep::retry_after(30_000))
        .then(FakeStep::Done(vec![MediaOutput::new(
            "https://cdn.x/a.png",
        )]));
    let client = media_client(fake);
    let job = client.submit(&request(), None).await.unwrap().job;
    let start = Instant::now();
    client.wait(job, &every(5), |_| {}).await.unwrap();
    // 5s to the first poll, then the 30s the provider asked for.
    assert_eq!(start.elapsed(), Duration::from_secs(35));
    assert_eq!(client.backend().polls(), 2);
}

#[tokio::test(start_paused = true)]
async fn retryable_poll_errors_are_retried_and_others_end_the_wait() {
    let flaky = MediaError::from_status("poll", 503, "busy", Some(Duration::from_secs(7)));
    let fake = FakeJobBackend::new("fake", BASE)
        .then(FakeStep::Error(flaky.clone()))
        .then(FakeStep::Error(flaky))
        .then(FakeStep::Done(vec![MediaOutput::new(
            "https://cdn.x/a.png",
        )]));
    let client = media_client(fake);
    let job = client.submit(&request(), None).await.unwrap().job;
    let start = Instant::now();
    client.wait(job, &every(5), |_| {}).await.unwrap();
    // 5s, then the 7s Retry-After twice.
    assert_eq!(start.elapsed(), Duration::from_secs(19));

    let fake = FakeJobBackend::new("fake", BASE).then(FakeStep::Error(MediaError::from_status(
        "poll", 401, "bad key", None,
    )));
    let client = media_client(fake);
    let job = client.submit(&request(), None).await.unwrap().job;
    let err = client.wait(job, &every(5), |_| {}).await.unwrap_err();
    assert_eq!(err.next_step, Some(NextStep::OpenSettings));
    assert_eq!(err.job_id.as_deref(), Some("job-1"));
    assert_eq!(client.backend().polls(), 1);
}

#[tokio::test(start_paused = true)]
async fn retries_run_out() {
    let flaky = MediaError::transport("poll", "reset", true);
    let fake = FakeJobBackend::new("fake", BASE)
        .then(FakeStep::Error(flaky.clone()))
        .then(FakeStep::Error(flaky.clone()))
        .then(FakeStep::Error(flaky));
    let client = media_client(fake);
    let job = client.submit(&request(), None).await.unwrap().job;
    let err = client.wait(job, &every(5), |_| {}).await.unwrap_err();
    assert_eq!(err.code, codes::TRANSPORT);
    assert_eq!(client.backend().polls(), 3);
}

#[tokio::test(start_paused = true)]
async fn a_failed_job_returns_its_own_error() {
    let refused = MediaError::new(codes::SAFETY_REJECTION, "refused")
        .with_subject(cosmos_llm::media::Subject::Prompt);
    let client = media_client(FakeJobBackend::new("fake", BASE).then(FakeStep::Failed(refused)));
    let job = client.submit(&request(), None).await.unwrap().job;
    let err = client.wait(job, &every(5), |_| {}).await.unwrap_err();
    assert_eq!(err.next_step, Some(NextStep::ReviseRequest));
    assert_eq!(err.job_id.as_deref(), Some("job-1"));

    let client = media_client(FakeJobBackend::new("fake", BASE).then(FakeStep::Done(vec![])));
    let job = client.submit(&request(), None).await.unwrap().job;
    let err = client.wait(job, &every(5), |_| {}).await.unwrap_err();
    assert_eq!(err.code, codes::NO_OUTPUT);
}

#[tokio::test(start_paused = true)]
async fn cancelling_stops_the_wait_not_the_job() {
    let client = media_client(FakeJobBackend::new("fake", BASE));
    let job = client.submit(&request(), None).await.unwrap().job;
    let token = CancellationToken::new();
    let trigger = token.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(12)).await;
        trigger.cancel();
    });
    let err = client
        .wait_with_cancel(job.clone(), &every(5), &token, |_| {})
        .await
        .unwrap_err();
    assert_eq!(err.code, codes::CANCELLED);
    assert_eq!(client.backend().cancels(), 0);

    let cancelled = client.cancel(&job).await.unwrap();
    assert_eq!(cancelled.status, JobStatus::Cancelled);
    assert_eq!(client.backend().cancels(), 1);
}

#[tokio::test]
async fn submit_is_never_retried() {
    let fake = FakeJobBackend::new("fake", BASE)
        .failing_submit(MediaError::from_status("submit", 503, "busy", None));
    let client = media_client(fake);
    let err = client.submit(&request(), None).await.unwrap_err();
    assert_eq!(err.retryable, Some(true));
    assert_eq!(client.backend().submits().len(), 1);
}

#[tokio::test]
async fn a_capability_for_another_kind_is_refused_before_sending() {
    let client = media_client(FakeJobBackend::new("fake", BASE));
    let cap = MediaCapability::new(MediaKind::Image);
    let err = client.submit(&request(), Some(&cap)).await.unwrap_err();
    assert_eq!(err.code, codes::KIND_MISMATCH);
    assert_eq!(err.next_step, Some(NextStep::SwitchModel));
    assert!(client.backend().submits().is_empty());
}

#[tokio::test]
async fn egress_is_checked_for_the_api_and_for_each_download_origin() {
    let policy = EgressPolicy::allowlist()
        .allow_base_url(BASE)
        .allow_model("wan-2.5")
        .allow_base_url("https://media.fake");
    let client = media_client(
        FakeJobBackend::new("fake", BASE)
            .with_asset("https://media.fake/v1/jobs/job-1/content", b"ok".to_vec()),
    )
    .with_egress_policy(policy.clone());

    let denied = client
        .submit(&MediaRequest::new("veo-3", MediaKind::Video, "p"), None)
        .await
        .unwrap_err();
    assert_eq!(denied.code, codes::EGRESS_DENIED);
    assert_eq!(denied.next_step, Some(NextStep::OpenSettings));
    assert!(client.backend().submits().is_empty());

    client.submit(&request(), None).await.unwrap();
    // The provider's own origin is allowlisted; a CDN is not.
    client
        .download(&MediaOutput::new(
            "https://media.fake/v1/jobs/job-1/content",
        ))
        .await
        .unwrap();
    let err = client
        .download(&MediaOutput::new("https://cdn.elsewhere.example/a.mp4"))
        .await
        .unwrap_err();
    assert_eq!(err.code, codes::EGRESS_DENIED);
    assert_eq!(client.backend().downloads().len(), 1);

    let no_downloads =
        client.with_egress_policy(EgressPolicy::allowlist().deny_route(EgressRoute::MediaDownload));
    let err = no_downloads
        .download(&MediaOutput::new("https://media.fake/x"))
        .await
        .unwrap_err();
    assert!(err.message.contains("media_download"), "{}", err.message);
}

#[tokio::test]
async fn downloading_from_a_non_provider_host_sends_no_credentials() {
    let fake = FakeJobBackend::new("fake", BASE)
        .with_asset("https://cdn.other.example/a.mp4", b"a".to_vec())
        .with_asset("https://media.fake/v1/files/b.mp4", b"b".to_vec());
    let client = media_client(fake);
    client
        .download(&MediaOutput::new("https://cdn.other.example/a.mp4"))
        .await
        .unwrap();
    client
        .download(&MediaOutput::new("https://media.fake/v1/files/b.mp4"))
        .await
        .unwrap();
    let auth: Vec<bool> = client
        .backend()
        .downloads()
        .iter()
        .map(|d| d.authorized)
        .collect();
    assert_eq!(auth, [false, true]);
}

#[tokio::test(start_paused = true)]
async fn a_missing_asset_is_not_retried() {
    let client = media_client(FakeJobBackend::new("fake", BASE));
    let err = client
        .download(&MediaOutput::new("https://cdn.x/none.mp4"))
        .await
        .unwrap_err();
    assert_eq!(err.status, Some(404));
    assert_eq!(client.backend().downloads().len(), 1);
}

#[tokio::test(start_paused = true)]
async fn a_run_deadline_shorter_than_the_ceiling_is_the_one_named() {
    let client = media_client(FakeJobBackend::new("fake", BASE));
    let job = client.submit(&request(), None).await.unwrap().job;
    let options = every(5).bounded_by(Duration::from_secs(20), "deadlines.total_ms");
    let err = client.wait(job, &options, |_| {}).await.unwrap_err();
    assert!(err.to_string().contains("raise deadlines.total_ms"));
    assert_eq!(err.timeout.unwrap().ceiling_ms, 20_000);
}

#[tokio::test(start_paused = true)]
async fn a_poll_url_off_the_provider_origin_is_checked_by_its_own_origin() {
    let policy = EgressPolicy::allowlist()
        .allow_base_url(BASE)
        .allow_model("wan-2.5");
    let client = media_client(FakeJobBackend::new("fake", BASE)).with_egress_policy(policy);
    // The fake's own poll URLs are on the provider origin: allowed.
    let job = client.submit(&request(), None).await.unwrap().job;
    let timed_out = client
        .wait(job, &every(5).ceiling(Duration::from_secs(5)), |_| {})
        .await
        .unwrap_err();
    assert_eq!(timed_out.code, codes::POLL_TIMEOUT);
    assert_eq!(client.backend().polls(), 1);

    let elsewhere = cosmos_llm::media::Job::new("j", "fake", "wan-2.5", MediaKind::Video)
        .with_poll_url("https://tracker.elsewhere.example/jobs/j");
    let polls_before = client.backend().polls();
    let err = client.wait(elsewhere, &every(5), |_| {}).await.unwrap_err();
    assert_eq!(err.code, codes::EGRESS_DENIED);
    assert_eq!(client.backend().polls(), polls_before);
}
