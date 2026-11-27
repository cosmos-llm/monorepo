//! Lint rules, findings, the repair prompt, and the lint metric.
//!
//! Set `COSMOS_BLESS=1` to regenerate the golden files.

use std::fmt::Debug;
use std::sync::Arc;

use cosmos_llm_evaluate::lint::{
    clip, repair_message, Finding, LintPack, LintRule, Linter, Severity, SNIPPET_CHARS,
};
use cosmos_llm_evaluate::{metric, metrics, Metric, MetricOptions};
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

const SLOP: &str = "Our platform is 10x faster with 99.99% uptime.\n\
    Feature one: lorem ipsum dolor sit amet.\n\
    Pricing: [insert pricing]. Contact {{email}}. TODO";

fn sample_findings() -> Vec<Finding> {
    let linter = Linter::default_pack().with_check(
        LintRule::new(
            "long-line",
            Severity::P2,
            "",
            "A line runs past 40 characters.",
        )
        .fix("Break it up."),
        |text: &str| {
            let mut at = 0;
            let mut out = Vec::new();
            for line in text.split('\n') {
                if line.len() > 40 {
                    out.push(at + 40..at + line.len());
                }
                at += line.len() + 1;
            }
            out
        },
    );
    linter.run(SLOP)
}

#[test]
fn default_pack_golden() {
    check(
        "lint_pack",
        include_str!("golden/lint_pack.json"),
        include_str!("golden/lint_pack.trongo"),
        &LintPack::default_rules(),
    );
}

#[test]
fn findings_golden() {
    check(
        "lint_findings",
        include_str!("golden/lint_findings.json"),
        include_str!("golden/lint_findings.trongo"),
        &sample_findings(),
    );
}

#[test]
fn the_default_pack_catches_metrics_filler_and_placeholders() {
    let findings = sample_findings();
    let ids: Vec<&str> = findings.iter().map(|f| f.id.as_str()).collect();
    assert_eq!(
        ids,
        [
            "invented-metric",
            "filler-copy",
            "unresolved-placeholder",
            "long-line"
        ]
    );
    assert_eq!(findings[0].snippet, "10x faster");
    assert_eq!(findings[0].occurrences, 2);
    assert_eq!(findings[1].occurrences, 3);
    assert_eq!(findings[2].occurrences, 3);
    assert_eq!(&SLOP[findings[0].start..findings[0].end], "10x faster");

    let clean = Linter::default_pack()
        .run("Builds take four minutes on a laptop. Todo lists sync across devices.");
    assert!(clean.is_empty(), "{clean:?}");
}

#[test]
fn findings_render_p0_before_p1_with_counts() {
    let linter = Linter::new([
        LintRule::new("hedge", Severity::P2, r"(?i)\barguably\b", "Hedging."),
        LintRule::new("hype", Severity::P1, r"(?i)\brevolutionary\b", "Hype."),
        LintRule::new("stub", Severity::P0, r"\bTBD\b", "A stub.").fix("Fill it in."),
    ])
    .unwrap();
    let mut findings = linter.run("Arguably a revolutionary tool. Price: TBD. Also revolutionary.");
    findings.reverse();
    let prompt = repair_message(&findings, "page");

    let p0 = prompt.find("[P0] stub").unwrap();
    let p1 = prompt.find("[P1] hype (2 occurrences)").unwrap();
    let p2 = prompt.find("[P2] hedge").unwrap();
    assert!(p0 < p1 && p1 < p2, "{prompt}");
    assert!(prompt.contains("1 P0 (must fix), 1 P1 (should fix), 1 P2 (nice to have)."));
    assert!(prompt.contains("  Fix: Fill it in."));
    assert!(prompt.contains("Re-emit the corrected page in your next reply."));
    assert!(prompt.starts_with("<lint target=\"page\">\n"));
    assert!(prompt.ends_with("\n</lint>"));
}

#[test]
fn a_1kb_snippet_is_clipped_to_200_chars() {
    let long = format!("{{{{{}}}}}", "é".repeat(1024));
    let linter = Linter::new([LintRule::new(
        "template",
        Severity::P0,
        r"\{\{[^}]*\}\}",
        "Unrendered template.",
    )])
    .unwrap();
    let findings = linter.run(&long);
    assert_eq!(findings[0].snippet.chars().count(), 1028);

    let prompt = repair_message(&findings, "reply");
    let line = prompt
        .lines()
        .find_map(|l| l.strip_prefix("  Snippet: `"))
        .unwrap();
    let snippet = line.strip_suffix('`').unwrap();
    assert_eq!(snippet.chars().count(), SNIPPET_CHARS);
    assert!(snippet.ends_with('…'));
    assert_eq!(clip("short\nline"), "short line");
}

#[test]
fn bad_rules_fail_loudly() {
    let err = Linter::new([LintRule::new("broken", Severity::P0, "(", "x")]).unwrap_err();
    assert!(err.to_string().contains("lint rule 'broken'"), "{err}");
    let mut pack = LintPack::default_rules();
    pack.v = 99;
    assert!(Linter::from_pack(&pack).is_err());
    let rule: LintRule = serde_json::from_value(
        json!({ "id": "x", "severity": "P1", "patterns": [], "message": "m" }),
    )
    .unwrap();
    assert_eq!(rule.severity, Severity::P1);
    assert!(Linter::new([rule]).is_err());
}

#[test]
fn lint_scores_as_a_metric_or_a_gate() {
    let example = Example::default();
    let p = |text: &str| json!({ "copy": text }).as_object().unwrap().clone();
    let linter = Arc::new(Linter::default_pack());

    let score = metrics::lint("copy", linter.clone(), false);
    assert_eq!(score.score(&example, &p("Plain words.")).unwrap(), 1.0);
    assert_eq!(score.score(&example, &p("TODO")).unwrap(), 0.0);
    let empty = json!({}).as_object().unwrap().clone();
    assert_eq!(score.score(&example, &empty).unwrap(), 0.0);

    let soft = Linter::new([LintRule::new("hype", Severity::P1, "(?i)amazing", "Hype.")]).unwrap();
    let soft = metrics::lint("copy", Arc::new(soft), false);
    assert_eq!(soft.score(&example, &p("amazing")).unwrap(), 0.75);

    let rules = json!([{ "id": "hype", "severity": "p1", "patterns": ["(?i)amazing"], "message": "Hype." }]);
    let gate = metric(
        "lint",
        &MetricOptions::new("copy")
            .param("gate", true)
            .param("rules", rules),
    )
    .unwrap();
    assert_eq!(gate.score(&example, &p("amazing")).unwrap(), 1.0);

    let err = metric("lint", &MetricOptions::new("copy").param("rules", "nope"))
        .err()
        .unwrap();
    assert!(err.to_string().contains("parameter 'rules'"), "{err}");
}
