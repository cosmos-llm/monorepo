//! `ModelHealth`: TTL marks on an injected clock, failure classes, routing.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use cosmos_llm::health::{implicates_model, DEFAULT_HEALTH_TTL};
use cosmos_llm::{FailureCategory, HealthSource, ModelHealth};

fn clocked(start: u64) -> (ModelHealth, Arc<AtomicU64>) {
    let now = Arc::new(AtomicU64::new(start));
    let clock = now.clone();
    (
        ModelHealth::new().with_clock(move || clock.load(Ordering::SeqCst)),
        now,
    )
}

#[test]
fn a_mark_past_its_ttl_is_gone_on_the_next_read() {
    let (health, now) = clocked(10_000);
    let mark = health.mark(
        "model-a",
        HealthSource::Conformance,
        "warning",
        "unknown tag",
        Duration::from_secs(5),
    );
    assert_eq!((mark.marked_at_ms, mark.expires_at_ms), (10_000, 15_000));
    assert!(health.is_degraded("model-a"));

    now.store(14_999, Ordering::SeqCst);
    assert_eq!(health.get("model-a").unwrap().reason, "warning");

    now.store(15_000, Ordering::SeqCst);
    assert!(health.get("model-a").is_none());
    // Evicted, not merely hidden: winding the clock back does not revive it.
    now.store(11_000, Ordering::SeqCst);
    assert!(health.get("model-a").is_none());
}

#[test]
fn a_new_mark_replaces_the_old_one() {
    let (health, now) = clocked(0);
    health.mark(
        "m",
        HealthSource::Manual,
        "manual",
        "",
        Duration::from_secs(1),
    );
    health.mark(
        "m",
        HealthSource::Conformance,
        "parse_error",
        "",
        DEFAULT_HEALTH_TTL,
    );
    now.store(2_000, Ordering::SeqCst);
    let mark = health.get("m").unwrap();
    assert_eq!(mark.source, HealthSource::Conformance);
    assert_eq!(mark.expires_at_ms, 24 * 60 * 60 * 1000);
}

#[test]
fn routing_skips_degraded_models_in_order() {
    let (health, _) = clocked(0);
    health.mark(
        "a",
        HealthSource::Manual,
        "manual",
        "",
        Duration::from_secs(60),
    );
    let candidates = vec!["a".to_owned(), "b".to_owned(), "c".to_owned()];
    assert_eq!(health.first_healthy(&candidates), Some("b"));
    assert_eq!(health.healthy(&candidates), ["b", "c"]);
    health.mark(
        "b",
        HealthSource::Manual,
        "manual",
        "",
        Duration::from_secs(60),
    );
    health.mark(
        "c",
        HealthSource::Manual,
        "manual",
        "",
        Duration::from_secs(60),
    );
    assert_eq!(health.first_healthy(&candidates), None);
    assert!(health.clear("a"));
    assert!(!health.clear("a"));
    assert_eq!(health.first_healthy(&candidates), Some("a"));
}

#[test]
fn only_failures_about_the_model_mark_it() {
    let (health, _) = clocked(0);
    let ttl = Duration::from_secs(60);
    let mark = health
        .mark_failure("m", FailureCategory::Server, ttl)
        .unwrap();
    assert_eq!(
        (mark.reason.as_str(), mark.source),
        ("server", HealthSource::Failure)
    );
    for category in [
        FailureCategory::ContextLength,
        FailureCategory::Authentication,
        FailureCategory::InsufficientQuota,
        FailureCategory::Cancelled,
        FailureCategory::Unknown,
    ] {
        assert!(!implicates_model(category), "{category}");
        assert!(health.mark_failure("n", category, ttl).is_none());
    }
    assert!(!health.is_degraded("n"));
}

#[test]
fn marks_save_and_load_keeping_only_live_ones() {
    let (health, now) = clocked(0);
    health.mark("a", HealthSource::Manual, "x", "", Duration::from_secs(10));
    health.mark("b", HealthSource::Manual, "y", "", Duration::from_secs(100));
    let saved = health.marks();
    assert_eq!(saved.len(), 2);

    now.store(50_000, Ordering::SeqCst);
    let (restored, later) = clocked(50_000);
    restored.load(saved);
    let live: Vec<String> = restored.marks().into_iter().map(|m| m.model).collect();
    assert_eq!(live, ["b"]);
    later.store(100_000, Ordering::SeqCst);
    assert!(restored.marks().is_empty());
    assert_eq!(health.marks().len(), 1, "a expired at 10s");
}
