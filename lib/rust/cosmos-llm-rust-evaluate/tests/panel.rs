//! The judge panel: composite, decisions, fallback, weak debate, golden IRs.
//!
//! Set `COSMOS_BLESS=1` to regenerate the golden files.

use std::fmt::Debug;

use cosmos_llm_evaluate::panel::{
    CritiqueReport, CritiqueStatus, Decision, Fallback, JudgeSpec, Judgment, Panel, PanelWarning,
    Round,
};
use cosmos_llm_evaluate::{metric, Metric, MetricOptions};
use cosmos_llm_example::Example;
use serde::{de::DeserializeOwned, Serialize};
use serde_json::json;

fn check<T>(name: &str, json: &str, trongo: &str, want: &T)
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

/// open-design's panel: the author is heard at weight 0.
fn theater() -> Panel {
    Panel::new(vec![
        JudgeSpec::new("designer", 0.0),
        JudgeSpec::new("critic", 0.4)
            .dimensions(["hierarchy", "contrast"])
            .rubric("Is the layout clear and legible?"),
        JudgeSpec::new("brand", 0.2),
        JudgeSpec::new("a11y", 0.2),
        JudgeSpec::new("copy", 0.2),
    ])
}

fn round_of(panel: &Panel, n: u32, scores: &[(&str, Option<f64>)]) -> Round {
    let judgments = scores
        .iter()
        .map(|(role, score)| {
            let j = Judgment::new(*role);
            match score {
                Some(s) => j.score(*s),
                None => j,
            }
        })
        .collect();
    panel.close_round(n, judgments)
}

fn sample_report() -> CritiqueReport {
    let panel = theater().max_rounds(2);
    let first = panel.close_round(
        1,
        vec![
            Judgment::new("designer").notes("Bold grid, one accent CTA."),
            Judgment::new("critic")
                .score(6.4)
                .dim("hierarchy", 6.0)
                .dim("contrast", 7.0)
                .must_fix(["Darken the CTA to 4.5:1.", "Use an 8px rhythm."]),
            Judgment::new("a11y")
                .score(7.0)
                .must_fix(["darken the  CTA to 4.5:1."]),
            Judgment::new("copy").score(8.0),
        ],
    );
    let second = panel.close_round(
        2,
        vec![
            Judgment::new("critic").score(8.6),
            Judgment::new("brand").score(8.0),
            Judgment::new("a11y").score(9.0),
            Judgment::new("copy").score(8.5),
        ],
    );
    panel.conclude(vec![first, second], None)
}

#[test]
fn panel_golden() {
    check(
        "panel",
        include_str!("golden/panel.json"),
        include_str!("golden/panel.trongo"),
        &theater(),
    );
}

#[test]
fn critique_report_golden() {
    check(
        "critique_report",
        include_str!("golden/critique_report.json"),
        include_str!("golden/critique_report.trongo"),
        &sample_report(),
    );
}

#[test]
fn the_sample_run_converges_in_round_two() {
    let report = sample_report();
    assert_eq!(report.status, CritiqueStatus::Converged);
    assert_eq!(report.chosen, Some(2));
    let first = &report.rounds[0];
    // (6.4*0.4 + 7*0.2 + 8*0.2) / 0.8, brand missing.
    assert_eq!(first.composite, Some(6.95));
    assert_eq!(first.must_fix_count, 2, "a repeated blocker counts once");
    assert_eq!(first.decision, Decision::Revise);
    assert_eq!(report.rounds[1].decision, Decision::Ship);
}

#[test]
fn a_judge_returning_nothing_is_excluded_and_the_rest_sum_to_one() {
    let panel = theater();
    let judgments = vec![
        Judgment::new("designer").score(10.0),
        Judgment::new("critic").score(8.0),
        Judgment::new("brand"),
        Judgment::new("a11y").score(6.0),
        Judgment::new("copy").score(f64::NAN),
    ];
    let weights = panel.effective_weights(&judgments);
    let roles: Vec<&str> = weights.iter().map(|(r, _)| r.as_str()).collect();
    assert_eq!(roles, ["critic", "a11y"]);
    let total: f64 = weights.iter().map(|(_, w)| w).sum();
    assert!((total - 1.0).abs() < 1e-12, "{total}");
    // (8*0.4 + 6*0.2) / 0.6; the weight-0 designer's 10 does not count.
    assert_eq!(panel.composite(&judgments), Some(7.3333));

    let nobody = round_of(&panel, 1, &[("designer", Some(9.0)), ("critic", None)]);
    assert_eq!(nobody.composite, None);
    assert_eq!(nobody.decision, Decision::Revise, "no verdict cannot ship");
}

#[test]
fn composite_8_5_with_one_must_fix_revises() {
    let panel = Panel::new(vec![JudgeSpec::new("critic", 1.0)]);
    let round = panel.close_round(
        1,
        vec![Judgment::new("critic")
            .score(8.5)
            .must_fix(["Cite the source."])],
    );
    assert_eq!(round.composite, Some(8.5));
    assert_eq!(round.decision, Decision::Revise);
    let clean = panel.close_round(1, vec![Judgment::new("critic").score(8.5)]);
    assert_eq!(clean.decision, Decision::Ship);
    let last = panel.close_round(3, vec![Judgment::new("critic").score(8.5).must_fix(["x"])]);
    assert_eq!(last.decision, Decision::Stop);
    // A blocker from a weight-0 seat still blocks.
    let panel = Panel::new(vec![
        JudgeSpec::new("author", 0.0),
        JudgeSpec::new("critic", 1.0),
    ]);
    let round = panel.close_round(
        1,
        vec![
            Judgment::new("author").must_fix(["Hero image is missing."]),
            Judgment::new("critic").score(9.0),
        ],
    );
    assert_eq!(round.decision, Decision::Revise);
}

#[test]
fn ship_best_returns_the_highest_round_preferring_the_later_on_a_tie() {
    let panel = theater();
    let rounds = vec![
        round_of(&panel, 1, &[("critic", Some(7.0))]),
        round_of(&panel, 2, &[("critic", Some(7.5))]),
        round_of(&panel, 3, &[("critic", Some(7.5))]),
    ];
    assert_eq!(rounds[2].decision, Decision::Stop);
    let report = panel.conclude(rounds.clone(), None);
    assert_eq!(
        report.status,
        CritiqueStatus::Fallback {
            kind: Fallback::ShipBest
        }
    );
    assert_eq!(report.chosen, Some(3));

    let rounds = vec![
        round_of(&panel, 1, &[("critic", Some(7.0))]),
        round_of(&panel, 2, &[("critic", Some(7.9))]),
        round_of(&panel, 3, &[("critic", None)]),
    ];
    assert_eq!(
        panel.select_fallback(&rounds),
        Some(2),
        "unscored ranks last"
    );

    let last = panel.clone().fallback(Fallback::ShipLast);
    assert_eq!(last.select_fallback(&rounds), Some(3));
    let fail = panel.fallback(Fallback::Fail);
    let report = fail.conclude(rounds, Some("author failed".into()));
    assert_eq!(report.status, CritiqueStatus::Failed);
    assert_eq!(report.chosen, None);
    assert_eq!(report.composite(), None);
}

#[test]
fn a_judge_copying_another_judges_must_fix_raises_weak_debate() {
    let panel = theater();
    let round = panel.close_round(
        1,
        vec![
            Judgment::new("critic")
                .score(6.0)
                .must_fix(["Raise contrast on the CTA.", "Shorten the headline."]),
            Judgment::new("brand")
                .score(6.0)
                .must_fix(["  raise CONTRAST on the   cta. "]),
            Judgment::new("copy")
                .score(6.0)
                .must_fix(["Shorten the headline.", "Drop the second CTA."]),
        ],
    );
    assert_eq!(
        round.warnings,
        [PanelWarning::WeakDebate {
            role: "brand".into(),
            copies: "critic".into()
        }]
    );

    let twins = panel.close_round(
        1,
        vec![
            Judgment::new("critic").score(6.0).must_fix(["Same thing."]),
            Judgment::new("a11y").score(6.0).must_fix(["same thing."]),
        ],
    );
    assert_eq!(
        twins.warnings,
        [PanelWarning::WeakDebate {
            role: "a11y".into(),
            copies: "critic".into()
        }],
        "identical lists warn once, against the earlier judge"
    );
}

#[test]
fn unknown_duplicate_and_out_of_range_judgments() {
    let panel = theater();
    let round = panel.close_round(
        1,
        vec![
            Judgment::new("intern").score(9.0),
            Judgment::new("critic").score(14.0),
            Judgment::new("critic").score(1.0),
        ],
    );
    assert_eq!(
        round.warnings,
        [
            PanelWarning::UnknownRole {
                role: "intern".into()
            },
            PanelWarning::ScoreClamped {
                role: "critic".into(),
                given: 14.0
            },
            PanelWarning::DuplicateRole {
                role: "critic".into()
            },
        ]
    );
    assert_eq!(round.composite, Some(10.0));
}

#[test]
fn claimed_composites_are_rechecked() {
    let panel = theater();
    let round = round_of(&panel, 1, &[("critic", Some(8.0)), ("copy", Some(7.0))]);
    assert_eq!(round.composite, Some(7.6667));
    assert_eq!(panel.check_claim(&round, 7.67), None);
    assert_eq!(
        panel.check_claim(&round, 8.6),
        Some(PanelWarning::CompositeMismatch {
            round: 1,
            claimed: 8.6,
            actual: Some(7.6667)
        })
    );
}

#[test]
fn invalid_panels_are_rejected() {
    assert!(theater().validate().is_ok());
    let bad = [
        Panel::new(vec![]),
        Panel::new(vec![JudgeSpec::new("a", 0.0)]),
        Panel::new(vec![JudgeSpec::new("a", 1.0), JudgeSpec::new("a", 1.0)]),
        Panel::new(vec![JudgeSpec::new("a", -1.0), JudgeSpec::new("b", 1.0)]),
        theater().threshold(11.0),
        theater().max_rounds(0),
        theater().scale(0.0),
    ];
    for panel in bad {
        assert!(panel.validate().is_err(), "{panel:?}");
    }
}

#[test]
fn judgments_lower_from_values() {
    let values = json!({
        "score": 7,
        "must_fix": "Fix contrast",
        "dims": { "contrast": "6.5" },
        "notes": null
    });
    let j = Judgment::from_values("a11y", values.as_object().unwrap()).unwrap();
    assert_eq!(j.score, Some(7.0));
    assert_eq!(j.must_fix, ["Fix contrast"]);
    assert_eq!(j.dims["contrast"], 6.5);

    let bad = json!({ "score": "great" });
    let err = Judgment::from_values("a11y", bad.as_object().unwrap()).unwrap_err();
    assert!(err.to_string().contains("judge 'a11y'"), "{err}");
    let bad = json!({ "must_fix": [1] });
    assert!(Judgment::from_values("a11y", bad.as_object().unwrap()).is_err());
}

#[test]
fn revision_message_lists_blockers_and_notes() {
    let report = sample_report();
    let message = theater().revision_message(&report.rounds[0]);
    assert!(message.starts_with("<critique round=\"1\">"));
    assert!(message.contains("scored 6.95 against a threshold of 8"));
    assert!(message.contains("- [critic] Darken the CTA to 4.5:1."));
    assert!(message.contains("- [designer] Bold grid, one accent CTA."));
    assert!(message.ends_with("</critique>"));
}

#[test]
fn critique_metrics_read_a_recorded_run() {
    let example = Example::default();
    let report = sample_report();
    let prediction = json!({ "critique": report }).as_object().unwrap().clone();
    let composite = metric("critique_composite", &MetricOptions::new("critique")).unwrap();
    let blockers = metric("critique_no_blockers", &MetricOptions::new("critique")).unwrap();
    assert!((composite.score(&example, &prediction).unwrap() - 0.854).abs() < 1e-9);
    assert_eq!(blockers.score(&example, &prediction).unwrap(), 1.0);

    let failed = theater().fallback(Fallback::Fail).conclude(
        vec![round_of(&theater(), 1, &[("critic", Some(7.0))])],
        None,
    );
    let failed = json!({ "critique": failed }).as_object().unwrap().clone();
    assert_eq!(composite.score(&example, &failed).unwrap(), 0.0);
    assert_eq!(blockers.score(&example, &failed).unwrap(), 0.0);

    let junk = json!({ "critique": "shipped" })
        .as_object()
        .unwrap()
        .clone();
    assert!(composite.score(&example, &junk).is_err());
}
