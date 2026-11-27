//! Rubric self-check: the prompt, scorecard splitting, coverage, and the
//! `rubric_adherence` metric.
//!
//! Set `COSMOS_BLESS=1` to regenerate the golden files.

use std::fmt::Debug;

use cosmos_llm_evaluate::rubric::{
    check, check_output, covers, find_scorecard, split, CardStatus, Coverage, CoverageStatus,
    RowStatus, Rubric, RubricRule, Scorecard, ScorecardRow, Segment, SkipReason,
};
use cosmos_llm_evaluate::{metric, metrics, Metric, MetricOptions};
use cosmos_llm_example::Example;
use serde::{de::DeserializeOwned, Serialize};
use serde_json::json;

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

fn rubric() -> Rubric {
    Rubric::new(vec![
        RubricRule::new("no-filler", "No placeholder copy")
            .check("No lorem ipsum or sample content anywhere on the page."),
        RubricRule::new("contrast", "Body text meets contrast requirements")
            .check("Body text contrast ratio is at least 4.5:1."),
        RubricRule::new("cite-numbers", "Every statistic cites its source"),
    ])
}

fn card(rows: Vec<ScorecardRow>) -> Scorecard {
    Scorecard::new(rows)
}

#[test]
fn a_scorecard_missing_one_rule_fails_with_it_uncovered() {
    let card = card(vec![
        ScorecardRow::new("no-filler", RowStatus::Pass),
        ScorecardRow::new("contrast", RowStatus::Fixed).note("Darkened the gray."),
    ]);
    let coverage = check(&rubric(), Some(&card));
    assert_eq!(coverage.status, CoverageStatus::Fail);
    assert_eq!(coverage.uncovered, ["cite-numbers"]);
    assert_eq!(coverage.covered, 2);
    assert!(coverage.failed.is_empty());
    assert_eq!(coverage.fixed, ["contrast"]);
    assert!((coverage.adherence() - 2.0 / 3.0).abs() < 1e-9);
}

#[test]
fn a_paraphrase_sharing_two_significant_words_covers_the_rule() {
    let rule = &rubric().rules[2];
    // "statistic" and "source" are shared; "every" is a stopword.
    assert!(covers("Each statistic now links its source", rule));
    // One shared word is not enough.
    assert!(!covers("Added a statistic", rule));

    let card = card(vec![
        ScorecardRow::new("No placeholder copy", RowStatus::Pass),
        ScorecardRow::new(
            "body text contrast ratio is at least 4.5:1",
            RowStatus::Pass,
        ),
        ScorecardRow::new("Each statistic now links its source", RowStatus::Pass),
    ]);
    let coverage = check(&rubric(), Some(&card));
    assert_eq!(coverage.status, CoverageStatus::Pass, "{coverage:?}");
    assert_eq!(coverage.adherence(), 1.0);
}

#[test]
fn matching_follows_the_length_floors() {
    let short = RubricRule::new("r1", "Tabs").check("Indent");
    // Assertion under 5 characters and check under 8: no substring match.
    assert!(!covers("tabs", &short));
    assert!(covers("R1", &short), "the id matches regardless of case");
    let rule = RubricRule::new("r2", "Use tabs").check("Indentation uses tabs");
    assert!(covers("use tabs everywhere", &rule));
    assert!(covers("tabs", &rule), "row inside the assertion");
    assert!(!covers("   ", &rule));
}

#[test]
fn no_scorecard_is_missing_and_an_empty_rubric_is_skipped() {
    let coverage = check(&rubric(), None);
    assert_eq!(coverage.status, CoverageStatus::Missing);
    assert_eq!(coverage.uncovered.len(), 3);
    assert_eq!(coverage.adherence(), 0.0);

    let coverage = check(&Rubric::default(), None);
    assert_eq!(coverage.status, CoverageStatus::Skipped);
    assert_eq!(coverage.skip_reason, Some(SkipReason::NoRules));

    let coverage = check_output(&rubric(), None);
    assert_eq!(coverage.skip_reason, Some(SkipReason::NoOutput));
    let coverage = check_output(&rubric(), Some("No card here."));
    assert_eq!(coverage.status, CoverageStatus::Missing);
}

#[test]
fn any_failed_row_fails_even_when_every_rule_is_covered() {
    let card = card(vec![
        ScorecardRow::new("no-filler", RowStatus::Pass),
        ScorecardRow::new("contrast", RowStatus::Fail).note("Needs a brand decision."),
        ScorecardRow::new("cite-numbers", RowStatus::Pass),
        ScorecardRow::new("something unrelated", RowStatus::Fail),
    ]);
    let coverage = check(&rubric(), Some(&card));
    assert_eq!(coverage.status, CoverageStatus::Fail);
    assert!(coverage.uncovered.is_empty());
    assert_eq!(coverage.failed, ["contrast"]);
    assert_eq!(coverage.failed_rows, 2);
}

#[test]
fn the_claimed_status_is_reported_not_trusted() {
    let mut card = card(vec![ScorecardRow::new("no-filler", RowStatus::Pass)]);
    card.status = Some(CardStatus::Pass);
    let coverage = check(&rubric(), Some(&card));
    assert_eq!(coverage.claimed, Some(CardStatus::Pass));
    assert_eq!(coverage.status, CoverageStatus::Fail);
}

#[test]
fn split_keeps_malformed_and_unclosed_cards_as_text() {
    let text = "Intro.\n<SCORECARD>```json\n{\"rows\": [{\"rule\": \"x\", \"status\": \"pass\"}]}\n```</Scorecard>\n\
        <scorecard>{not json}</scorecard> mid <scorecards>no</scorecards> <scorecard>{\"rows\": []}";
    let segments = split(text);
    assert_eq!(segments.len(), 3, "{segments:?}");
    assert!(matches!(&segments[0], Segment::Text { text } if text == "Intro.\n"));
    let Segment::Card { card, raw } = &segments[1] else {
        panic!("expected a card");
    };
    assert_eq!(card.rows[0].rule, "x");
    assert!(raw.starts_with("<SCORECARD>") && raw.ends_with("</Scorecard>"));
    let Segment::Text { text: rest } = &segments[2] else {
        panic!("expected text");
    };
    assert!(rest.contains("{not json}") && rest.ends_with("{\"rows\": []}"));

    let rebuilt: String = segments
        .iter()
        .map(|s| match s {
            Segment::Text { text } => text.as_str(),
            Segment::Card { raw, .. } => raw.as_str(),
            _ => unreachable!(),
        })
        .collect();
    assert_eq!(rebuilt, text);
}

#[test]
fn the_first_card_wins() {
    let text = "<scorecard>{\"summary\": \"first\"}</scorecard><scorecard>{\"summary\": \"second\"}</scorecard>";
    assert_eq!(find_scorecard(text).unwrap().summary, "first");
    assert!(find_scorecard("<scorecard>[1, 2]</scorecard>").is_none());
}

#[test]
fn the_prompt_lists_every_rule_and_the_schema_limits_ids() {
    let text = rubric().prompt_text();
    assert!(text.contains("- `no-filler`: No placeholder copy\n  Check: No lorem ipsum"));
    assert!(text.contains("- `cite-numbers`: Every statistic cites its source\n\n<scorecard>"));
    assert!(text.trim_end().ends_with("do not add rules of your own."));
    let schema = rubric().scorecard_schema();
    assert_eq!(
        schema["properties"]["rows"]["items"]["properties"]["rule"]["enum"],
        json!(["no-filler", "contrast", "cite-numbers"])
    );
}

#[test]
fn the_metric_reads_text_or_a_card_and_can_gate() {
    let example = Example::default();
    let reply = r#"Page.
<scorecard>{"status": "pass", "rows": [
  {"rule": "no-filler", "status": "pass"},
  {"rule": "contrast", "status": "fail"},
  {"rule": "cite-numbers", "status": "pass"}]}</scorecard>"#;
    let prediction = json!({ "reply": reply }).as_object().unwrap().clone();
    let soft = metrics::rubric_adherence("reply", rubric(), false);
    assert!((soft.score(&example, &prediction).unwrap() - 2.0 / 3.0).abs() < 1e-9);
    let gate = metrics::rubric_adherence("reply", rubric(), true);
    assert_eq!(gate.score(&example, &prediction).unwrap(), 0.0);

    let card = json!({ "card": { "rows": [
        {"rule": "no-filler", "status": "pass"},
        {"rule": "contrast", "status": "fixed"},
        {"rule": "cite-numbers", "status": "pass"}] } });
    let prediction = card.as_object().unwrap().clone();
    assert_eq!(
        metrics::rubric_adherence("card", rubric(), true)
            .score(&example, &prediction)
            .unwrap(),
        1.0
    );
    let missing = json!({}).as_object().unwrap().clone();
    assert_eq!(soft.score(&example, &missing).unwrap(), 0.0);
    let bad = json!({ "reply": 7 }).as_object().unwrap().clone();
    assert!(soft.score(&example, &bad).is_err());
}

#[test]
fn the_registered_metric_needs_rules() {
    let rules = serde_json::to_value(&rubric().rules).unwrap();
    let m = metric(
        "rubric_adherence",
        &MetricOptions::new("reply")
            .param("rules", rules)
            .param("gate", true),
    )
    .unwrap();
    let prediction = json!({ "reply": "no card" }).as_object().unwrap().clone();
    assert_eq!(m.score(&Example::default(), &prediction).unwrap(), 0.0);
    assert!(metric("rubric_adherence", &MetricOptions::new("reply")).is_err());
}

#[test]
fn rubric_golden() {
    check_golden(
        "rubric",
        include_str!("golden/rubric.json"),
        include_str!("golden/rubric.trongo"),
        &rubric(),
    );
}

fn sample_card() -> Scorecard {
    let mut card = card(vec![
        ScorecardRow::new("no-filler", RowStatus::Pass),
        ScorecardRow::new("contrast", RowStatus::Fixed).note("Darkened body text to #333."),
        ScorecardRow::new("Each statistic now links its source", RowStatus::Fail)
            .note("The uptime figure has no source yet."),
    ]);
    card.status = Some(CardStatus::Partial);
    card.summary = "2/3 passed, 1 fixed".to_owned();
    card
}

#[test]
fn scorecard_golden() {
    check_golden(
        "scorecard",
        include_str!("golden/scorecard.json"),
        include_str!("golden/scorecard.trongo"),
        &sample_card(),
    );
}

#[test]
fn coverage_golden() {
    let coverage: Coverage = check(&rubric(), Some(&sample_card()));
    assert_eq!(coverage.status, CoverageStatus::Fail);
    check_golden(
        "rubric_coverage",
        include_str!("golden/rubric_coverage.json"),
        include_str!("golden/rubric_coverage.trongo"),
        &coverage,
    );
}
