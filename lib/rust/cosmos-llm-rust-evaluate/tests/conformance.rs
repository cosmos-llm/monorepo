//! Conformance classification, reports, and the rollout ratchet.
//!
//! Set `COSMOS_BLESS=1` to regenerate the golden files.

use std::fmt::Debug;

use cosmos_llm_evaluate::conformance::{
    classify, ConformanceReport, ConformanceRow, DegradedReason, FailedReason, Observation, Outcome,
};
use cosmos_llm_evaluate::ratchet::{
    evaluate, DailyStat, HoldReason, RatchetDecision, RatchetPolicy,
};
use serde::{de::DeserializeOwned, Serialize};

fn check_golden<T>(name: &str, json: &str, trongo: &str, want: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    if std::env::var_os("COSMOS_BLESS").is_some() {
        let dir = format!("{}/tests/golden", env!("CARGO_MANIFEST_DIR"));
        std::fs::write(
            format!("{dir}/{name}.json"),
            serde_json::to_string_pretty(want).unwrap() + "\n",
        )
        .unwrap();
        #[cfg(feature = "trongo")]
        std::fs::write(
            format!("{dir}/{name}.trongo"),
            cosmos_llm_evaluate::trongo::to_trongo(want).unwrap() + "\n",
        )
        .unwrap();
        return;
    }
    let ir: T = serde_json::from_str(json).unwrap();
    assert_eq!(&ir, want, "{name}.json");
    let back: T = serde_json::from_str(&serde_json::to_string(&ir).unwrap()).unwrap();
    assert_eq!(&back, want);
    #[cfg(feature = "trongo")]
    {
        use cosmos_llm_evaluate::trongo::{from_trongo, to_trongo};
        let ir: T = from_trongo(trongo).unwrap();
        assert_eq!(&ir, want, "{name}.trongo");
        let back: T = from_trongo(&to_trongo(&ir).unwrap()).unwrap();
        assert_eq!(&back, want);
    }
    #[cfg(not(feature = "trongo"))]
    let _ = trongo;
}

#[test]
fn a_warning_after_a_clean_result_is_degraded_not_shipped() {
    let seen = Observation::complete().with_warning("duplicate <SHIP> skipped at byte 900");
    assert_eq!(
        classify(&seen),
        Outcome::Degraded {
            reason: DegradedReason::Warning,
            detail: "duplicate <SHIP> skipped at byte 900".to_owned(),
        }
    );
    assert!(!seen.clean_parse());
}

#[test]
fn the_rules_apply_in_order() {
    // 1. A parser error outranks everything, even another error.
    let mut seen = Observation::parse_failed("malformed reply at byte 3");
    seen.error = Some("connection reset".to_owned());
    assert!(matches!(
        classify(&seen),
        Outcome::Degraded {
            reason: DegradedReason::ParseError,
            ..
        }
    ));
    // 2. Any other error fails.
    let seen = Observation::errored("connection reset").with_warning("w");
    assert!(matches!(
        classify(&seen),
        Outcome::Failed {
            reason: FailedReason::Error,
            ..
        }
    ));
    // 3. A warning outranks a missing result.
    let seen = Observation::default().with_warning("a").with_warning("b");
    assert_eq!(
        classify(&seen),
        Outcome::Degraded {
            reason: DegradedReason::Warning,
            detail: "a (and 1 more)".to_owned()
        }
    );
    // 4. A result without every part.
    let seen = Observation::incomplete(["copy", "a11y"]);
    assert_eq!(
        classify(&seen),
        Outcome::Degraded {
            reason: DegradedReason::IncompleteResult,
            detail: "missing: copy, a11y".to_owned()
        }
    );
    // 5 and 6.
    assert_eq!(classify(&Observation::complete()), Outcome::Shipped);
    assert!(matches!(
        classify(&Observation::default()),
        Outcome::Failed {
            reason: FailedReason::NoResult,
            ..
        }
    ));
}

fn sample_report() -> ConformanceReport {
    let seen = [
        Observation::complete(),
        Observation::complete().with_warning("unknown tag <NOTE> skipped at byte 120"),
        Observation::incomplete(["copy"]),
        Observation::errored("model call failed: timeout"),
        Observation::complete(),
    ];
    let rows = seen
        .iter()
        .enumerate()
        .rev()
        .map(|(i, o)| ConformanceRow::from_observation(i, o))
        .collect();
    ConformanceReport::new("mock-model", "critique", rows)
}

#[test]
fn a_report_counts_outcomes_and_rates() {
    let report = sample_report();
    assert_eq!(report.rows[0].index, 0, "rows are sorted");
    assert_eq!(
        (
            report.runs(),
            report.shipped(),
            report.degraded(),
            report.failed()
        ),
        (5, 2, 2, 1)
    );
    assert_eq!(report.clean(), 4);
    assert!((report.shipped_rate() - 0.4).abs() < 1e-9);
    assert!((report.clean_parse_rate() - 0.8).abs() < 1e-9);
    assert_eq!(report.first_protocol_problem().unwrap().index, 1);
    assert_eq!(
        report.summary(),
        "mock-model on critique: 40.0% shipped, 80.0% clean (2/5 shipped, 2 degraded, 1 failed)"
    );
    let stat = DailyStat::from_report("2026-11-27", &report);
    assert_eq!(stat, DailyStat::new("2026-11-27", 5, 2, 4));

    let empty = ConformanceReport::new("m", "x", Vec::new());
    assert_eq!(empty.shipped_rate(), 0.0);
    assert!(empty.first_protocol_problem().is_none());
}

#[test]
fn a_call_error_is_not_a_protocol_problem() {
    let rows = vec![ConformanceRow::from_observation(
        0,
        &Observation::errored("503"),
    )];
    assert!(ConformanceReport::new("m", "x", rows)
        .first_protocol_problem()
        .is_none());
}

/// `n` days ending 2026-11-27, oldest first.
fn window(n: i64) -> Vec<String> {
    // 2026-11-27 minus k days, for k < 27, stays in November.
    (0..n)
        .rev()
        .map(|k| format!("2026-11-{:02}", 27 - k))
        .collect()
}

fn passing(dates: &[String]) -> Vec<DailyStat> {
    dates
        .iter()
        .map(|d| DailyStat::new(d.clone(), 20, 19, 20))
        .collect()
}

const TODAY: &str = "2026-11-27";

#[test]
fn fourteen_passing_days_promote() {
    let stats = passing(&window(14));
    assert_eq!(
        evaluate(&stats, &RatchetPolicy::default(), TODAY),
        RatchetDecision::Promote { evidence_days: 14 }
    );
}

#[test]
fn thirteen_passing_days_and_one_missing_hold_naming_the_date() {
    let mut dates = window(14);
    let gap = dates.remove(5);
    assert_eq!(gap, "2026-11-19");
    let decision = evaluate(&passing(&dates), &RatchetPolicy::default(), TODAY);
    assert_eq!(
        decision,
        RatchetDecision::Hold {
            reason: HoldReason::MissingDays {
                dates: vec!["2026-11-19".to_owned()]
            },
            passing_days: 13,
            observed_days: 13,
        }
    );
    let RatchetDecision::Hold { reason, .. } = decision else {
        unreachable!()
    };
    assert_eq!(reason.to_string(), "no data for 2026-11-19");
}

#[test]
fn a_day_under_half_the_threshold_demotes_and_one_at_it_holds() {
    let dates = window(14);
    let mut stats = passing(&dates);
    stats[3] = DailyStat::new(dates[3].clone(), 100, 40, 100);
    assert_eq!(
        evaluate(&stats, &RatchetPolicy::default(), TODAY),
        RatchetDecision::Demote {
            date: dates[3].clone(),
            shipped_rate: 0.4,
            floor: 0.45,
        }
    );

    stats[3] = DailyStat::new(dates[3].clone(), 100, 50, 100);
    assert_eq!(
        evaluate(&stats, &RatchetPolicy::default(), TODAY),
        RatchetDecision::Hold {
            reason: HoldReason::BelowThreshold {
                dates: vec![dates[3].clone()]
            },
            passing_days: 13,
            observed_days: 14,
        }
    );
}

#[test]
fn a_demote_is_not_hidden_by_missing_days() {
    let stats = vec![DailyStat::new(TODAY, 10, 1, 10)];
    assert!(matches!(
        evaluate(&stats, &RatchetPolicy::default(), TODAY),
        RatchetDecision::Demote { .. }
    ));
}

#[test]
fn days_are_run_weighted_across_rows() {
    let dates = window(2);
    let policy = RatchetPolicy::default().window_days(2);
    let mut stats = passing(&dates);
    // 0/10 and 90/90 on one day: 0.90 over 100 runs, which passes. A plain
    // mean of the two rates (0.45) would have demoted it.
    stats.push(DailyStat::new(dates[0].clone(), 10, 0, 10));
    stats.push(DailyStat::new(dates[0].clone(), 90, 90, 90));
    stats.remove(0);
    assert_eq!(
        evaluate(&stats, &policy, TODAY),
        RatchetDecision::Promote { evidence_days: 2 }
    );
}

#[test]
fn bad_input_holds_with_a_reason() {
    let mut stats = passing(&window(14));
    stats.push(DailyStat::new("2026-11-31", 1, 1, 1));
    stats.push(DailyStat::new(TODAY, 0, 0, 0));
    stats.push(DailyStat::new(TODAY, 2, 3, 0));
    let RatchetDecision::Hold {
        reason: HoldReason::InvalidStats { problems },
        ..
    } = evaluate(&stats, &RatchetPolicy::default(), TODAY)
    else {
        panic!("expected a hold on invalid stats");
    };
    assert_eq!(problems.len(), 3, "{problems:?}");

    for policy in [
        RatchetPolicy::default().window_days(0),
        RatchetPolicy::default().shipped_threshold(1.5),
        RatchetPolicy::default().clean_parse_threshold(f64::NAN),
        RatchetPolicy::default().demote_ratio(-0.1),
    ] {
        assert!(matches!(
            evaluate(&passing(&window(14)), &policy, TODAY),
            RatchetDecision::Hold {
                reason: HoldReason::InvalidPolicy { .. },
                ..
            }
        ));
    }
    assert!(matches!(
        evaluate(&[], &RatchetPolicy::default(), "yesterday"),
        RatchetDecision::Hold {
            reason: HoldReason::InvalidToday { .. },
            ..
        }
    ));
}

#[test]
fn rows_outside_the_window_are_ignored_and_dates_cross_months() {
    let policy = RatchetPolicy::default().window_days(3);
    let stats = vec![
        DailyStat::new("2026-11-30", 10, 10, 10),
        DailyStat::new("2026-12-01", 10, 10, 10),
        DailyStat::new("2026-12-02", 10, 10, 10),
        DailyStat::new("2026-11-01", 10, 0, 0),
    ];
    assert_eq!(
        evaluate(&stats, &policy, "2026-12-02"),
        RatchetDecision::Promote { evidence_days: 3 }
    );
}

#[test]
fn observation_golden() {
    let seen = Observation::incomplete(["copy"]).with_warning("unknown tag <NOTE> at byte 120");
    check_golden(
        "conformance_observation",
        include_str!("golden/conformance_observation.json"),
        include_str!("golden/conformance_observation.trongo"),
        &seen,
    );
}

#[test]
fn report_golden() {
    check_golden(
        "conformance_report",
        include_str!("golden/conformance_report.json"),
        include_str!("golden/conformance_report.trongo"),
        &sample_report(),
    );
}

#[test]
fn ratchet_golden() {
    check_golden(
        "ratchet_policy",
        include_str!("golden/ratchet_policy.json"),
        include_str!("golden/ratchet_policy.trongo"),
        &RatchetPolicy::default(),
    );
    let stats = vec![
        DailyStat::new("2026-11-26", 20, 19, 20),
        DailyStat::new("2026-11-27", 20, 17, 19),
    ];
    check_golden(
        "ratchet_stats",
        include_str!("golden/ratchet_stats.json"),
        include_str!("golden/ratchet_stats.trongo"),
        &stats,
    );
    let decisions = vec![
        RatchetDecision::Promote { evidence_days: 14 },
        evaluate(&stats, &RatchetPolicy::default().window_days(3), TODAY),
        RatchetDecision::Demote {
            date: "2026-11-20".to_owned(),
            shipped_rate: 0.4,
            floor: 0.45,
        },
    ];
    check_golden(
        "ratchet_decisions",
        include_str!("golden/ratchet_decisions.json"),
        include_str!("golden/ratchet_decisions.trongo"),
        &decisions,
    );
}
