//! Golden-file round trips for the prompt IRs, through JSON and TrongoScript.
//!
//! Set `COSMOS_BLESS=1` to regenerate the `.trongo` files from the expected
//! values.

use std::fmt::Debug;

use cosmos_llm_context::{
    BodyRef, CacheDrift, CacheHint, Catalog, CatalogEntry, CheckRef, Detector, DriftReason,
    InlineBodies, IntentSignal, Position, ProfilePredicate, PromptPlan, PromptSection, RuleMode,
    RulePack, RuleRequest, RuleSet, RunProfile, SectionKey, SectionKind, SignalLatch, Speaker,
    Stability, TokenCounts, Utterance,
};
use serde::{de::DeserializeOwned, Serialize};

fn expected() -> PromptPlan {
    PromptPlan::new()
        .with_section(PromptSection::text(
            SectionKind::Base,
            "You are a coding agent.",
        ))
        .with_section(PromptSection::text(
            SectionKind::ToolGuidance,
            "Prefer read before edit.",
        ))
        .with_section(
            PromptSection::text(
                SectionKind::Instructions,
                "Instructions from /repo/AGENTS.md:\n\nRun cargo test.",
            )
            .with_source("/repo/AGENTS.md")
            .with_cache(CacheHint::Ephemeral),
        )
        .with_section(PromptSection::text(
            SectionKind::Environment,
            "<environment>\nWorking directory: /repo\n</environment>",
        ))
}

/// Sections added out of cache order, with every 1100 field in use.
fn tiers() -> PromptPlan {
    PromptPlan::new()
        .with_section(PromptSection::text(
            SectionKind::Reminder,
            "The user asked for a short answer.",
        ))
        .with_section(PromptSection::text(
            SectionKind::Base,
            "You are a coding agent.",
        ))
        .with_section(PromptSection::text(
            SectionKind::ToolGuidance,
            "Prefer read before edit.",
        ))
        .with_section(
            PromptSection::text(
                SectionKind::Override,
                "No tools are available. Answer in text.",
            )
            .with_precedence("This overrides every rule below.")
            .with_requires(ProfilePredicate::NoTools),
        )
        .with_section(
            PromptSection::text(SectionKind::Mode, "Mode: ask.")
                .with_requires(ProfilePredicate::mode("ask")),
        )
        .with_section(PromptSection::text(
            SectionKind::Memory,
            "The user prefers two-space indents.",
        ))
        .with_section(
            PromptSection::text(SectionKind::Skill, "Review the diff, then list findings.")
                .with_source("/skills/review/SKILL.md")
                .with_cache(CacheHint::Ephemeral)
                .with_precedence("Project instructions win over this skill.")
                .with_requires(ProfilePredicate::All {
                    of: vec![
                        ProfilePredicate::Tools,
                        ProfilePredicate::negate(ProfilePredicate::mode("ask")),
                    ],
                }),
        )
        .with_section(
            PromptSection::text(SectionKind::Instructions, "Never commit secrets.")
                .with_stability(Stability::Static)
                .with_position(Position::Tail),
        )
}

fn profile() -> RunProfile {
    RunProfile::text_only()
        .with_mode("ask")
        .with_modality("text")
}

/// Checks `name.json` and `name.trongo` against `want`, and both round trips.
fn check<T>(name: &str, json: &str, trongo: &str, want: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    // Golden JSON is hand-written, except where it holds hashes: set
    // `COSMOS_BLESS_JSON=1` to regenerate those.
    if std::env::var_os("COSMOS_BLESS_JSON").is_some() && name.starts_with("digest_") {
        let path = format!("{}/tests/golden/{name}.json", env!("CARGO_MANIFEST_DIR"));
        std::fs::write(path, serde_json::to_string_pretty(want).unwrap() + "\n").unwrap();
        return;
    }
    let ir: T = serde_json::from_str(json).unwrap();
    assert_eq!(&ir, want, "{name}.json");
    let back: T = serde_json::from_str(&serde_json::to_string(&ir).unwrap()).unwrap();
    assert_eq!(&back, want);
    #[cfg(feature = "trongo")]
    {
        use cosmos_llm_context::trongo::{from_trongo, to_trongo};
        if std::env::var_os("COSMOS_BLESS").is_some() {
            let path = format!("{}/tests/golden/{name}.trongo", env!("CARGO_MANIFEST_DIR"));
            std::fs::write(path, to_trongo(want).unwrap() + "\n").unwrap();
        } else {
            let ir: T = from_trongo(trongo).unwrap();
            assert_eq!(&ir, want, "{name}.trongo");
            let back: T = from_trongo(&to_trongo(&ir).unwrap()).unwrap();
            assert_eq!(&back, want);
        }
    }
    #[cfg(not(feature = "trongo"))]
    let _ = trongo;
}

#[test]
fn prompt_plan_golden() {
    check(
        "prompt_plan",
        include_str!("golden/prompt_plan.json"),
        include_str!("golden/prompt_plan.trongo"),
        &expected(),
    );
    assert_eq!(expected().cache_breakpoints(), vec![2]);
}

#[test]
fn prompt_plan_tiers_golden() {
    check(
        "prompt_plan_tiers",
        include_str!("golden/prompt_plan_tiers.json"),
        include_str!("golden/prompt_plan_tiers.trongo"),
        &tiers(),
    );
    check(
        "run_profile",
        include_str!("golden/run_profile.json"),
        include_str!("golden/run_profile.trongo"),
        &profile(),
    );

    let ask = tiers().prepare(&profile()).unwrap();
    assert_eq!(
        ask.render(),
        "This overrides every rule below.\nNo tools are available. Answer in text.\n\n\
         You are a coding agent.\n\n\
         The user prefers two-space indents.\n\n\
         Mode: ask.\n\n\
         The user asked for a short answer.\n\n\
         Never commit secrets."
    );

    let agent = tiers()
        .prepare(&RunProfile::with_tools().with_mode("agent"))
        .unwrap();
    assert_eq!(
        agent.render(),
        "You are a coding agent.\n\n\
         Prefer read before edit.\n\n\
         The user prefers two-space indents.\n\n\
         Project instructions win over this skill.\nReview the diff, then list findings.\n\n\
         The user asked for a short answer.\n\n\
         Never commit secrets."
    );
    assert_eq!(agent.cache_breakpoints(), vec![3]);
}

#[test]
fn digest_golden() {
    let agent = RunProfile::with_tools().with_mode("agent");
    let before = tiers().prepare(&agent).unwrap();
    let mut changed = tiers();
    changed.sections[5] = PromptSection::text(SectionKind::Memory, "The user prefers tabs.");
    let after = changed.prepare(&agent).unwrap();

    let digest = after.digest();
    let drift = digest.diff(&before.digest());
    let blame = digest.attribute(&TokenCounts::new(1200, 300, 900));

    let CacheDrift::Miss { reason, changed } = &drift else {
        panic!("expected a miss");
    };
    assert_eq!(*reason, DriftReason::Changed);
    assert_eq!(changed.len(), 1);
    assert_eq!(changed[0].kind, SectionKind::Memory);
    for col in [
        blame.sections.iter().map(|s| s.input).sum::<u64>(),
        blame.sections.iter().map(|s| s.cache_write).sum::<u64>(),
        blame.sections.iter().map(|s| s.cache_read).sum::<u64>(),
    ]
    .iter()
    .zip([1200, 300, 900])
    {
        assert_eq!(*col.0, col.1);
    }

    check(
        "digest_plan",
        include_str!("golden/digest_plan.json"),
        include_str!("golden/digest_plan.trongo"),
        &digest,
    );
    check(
        "digest_drift",
        include_str!("golden/digest_drift.json"),
        include_str!("golden/digest_drift.trongo"),
        &drift,
    );
    check(
        "digest_blame",
        include_str!("golden/digest_blame.json"),
        include_str!("golden/digest_blame.trongo"),
        &blame,
    );
}

fn signals() -> Vec<IntentSignal> {
    vec![
        IntentSignal::new(
            "deck",
            Detector::regex(r"\b(slides?|deck|presentation)\b", "i"),
        )
        .gating(SectionKey::labelled(SectionKind::Skill, "deck")),
        IntentSignal::new("media", Detector::any_of(["image", "video", "audio"]))
            .gating(SectionKey::kind(SectionKind::Reminder)),
    ]
}

fn utterances() -> Vec<Utterance> {
    vec![
        Utterance::user("Make a deck from these notes."),
        Utterance::assistant("Here are the slides."),
        Utterance::new(Speaker::Tool, "notes.md: 40 lines"),
        Utterance::user("Context window is 90% full.").synthetic(),
    ]
}

#[test]
fn intent_signal_golden() {
    check(
        "intent_signals",
        include_str!("golden/intent_signals.json"),
        include_str!("golden/intent_signals.trongo"),
        &signals(),
    );
    check(
        "utterances",
        include_str!("golden/utterances.json"),
        include_str!("golden/utterances.trongo"),
        &utterances(),
    );
    let update = SignalLatch::new()
        .update(&utterances(), &signals())
        .unwrap();
    assert_eq!(update.newly_fired, ["deck"]);
    let latch = update
        .latch
        .update(&[Utterance::user("Add an image.")], &signals())
        .unwrap()
        .latch;
    check(
        "signal_latch",
        include_str!("golden/signal_latch.json"),
        include_str!("golden/signal_latch.trongo"),
        &latch,
    );
    let profile = RunProfile::with_tools().with_signals(latch.fired.iter().cloned());
    assert!(ProfilePredicate::signal("media").holds(&profile));
    assert_eq!(
        serde_json::to_value(&profile).unwrap(),
        serde_json::json!({"tools": true, "signals": ["deck", "media"]})
    );
}

fn catalog() -> Catalog {
    Catalog::new("design-systems")
        .with_entry(CatalogEntry::new(
            "dusk",
            "Muted purples",
            BodyRef::vfs("systems/dusk.md"),
        ))
        .with_entry(CatalogEntry::new(
            "mono",
            "Black and white",
            BodyRef::store("mono"),
        ))
        .with_entry(CatalogEntry::new(
            "neon",
            "High contrast",
            BodyRef::inline("Neon: #39ff14 on #000."),
        ))
        .with_fetch_hint("Fetch a system before using its colors.")
        .with_inline_cap(4096)
}

#[test]
fn catalog_golden() {
    check(
        "catalog",
        include_str!("golden/catalog.json"),
        include_str!("golden/catalog.trongo"),
        &catalog(),
    );
    let index = catalog()
        .lower(&RunProfile::with_tools(), &InlineBodies)
        .unwrap();
    assert_eq!(
        index.sections[0].rendered(),
        "Catalog \"design-systems\":\n\
         - dusk: Muted purples\n\
         - mono: Black and white\n\
         - neon: High contrast\n\
         Fetch a system before using its colors."
    );
    // The index slots into a plan as a session-stable section.
    let plan = PromptPlan::new()
        .with_section(PromptSection::text(SectionKind::Base, "Base."))
        .with_section(index.sections[0].clone());
    assert_eq!(
        plan.prepare(&RunProfile::with_tools()).unwrap().sections[1].stability,
        Stability::Session
    );
    assert_eq!(
        plan.prepare(&RunProfile::text_only())
            .unwrap()
            .sections
            .len(),
        1
    );
}

fn rule_set() -> RuleSet {
    RuleSet::new()
        .with_pack(RulePack::new("typography", "Use a modular scale."))
        .with_pack(
            RulePack::new("anti-slop", "No emoji as icons.")
                .with_check(CheckRef::new("anti-slop/p0")),
        )
        .with_pack(RulePack::new("contrast", "Keep body text at 4.5:1."))
        .with_root("/repo/.cosmos/rules")
        .with_future("motion")
}

fn rule_request() -> RuleRequest {
    RuleRequest::new()
        .requires(["typography", "motion"])
        .applies(["contrast", "anti-slop"])
        .invariants(["typography"])
        .exempt(["contrast"])
}

#[test]
fn rule_pack_golden() {
    check(
        "rule_set",
        include_str!("golden/rule_set.json"),
        include_str!("golden/rule_set.trongo"),
        &rule_set(),
    );
    check(
        "rule_request",
        include_str!("golden/rule_request.json"),
        include_str!("golden/rule_request.trongo"),
        &rule_request(),
    );
    // The root does not exist, so `motion` is missing but listed as future.
    let resolved = rule_set()
        .resolve(&rule_request(), RuleMode::Strict)
        .unwrap();
    check(
        "resolved_rules",
        include_str!("golden/resolved_rules.json"),
        include_str!("golden/resolved_rules.trongo"),
        &resolved,
    );
    let plan = PromptPlan::new()
        .with_section(PromptSection::text(SectionKind::Base, "Base."))
        .with_section(resolved.to_section().unwrap());
    let ordered = plan.prepare(&RunProfile::with_tools()).unwrap();
    assert_eq!(ordered.sections[1].kind, SectionKind::RulePack);
    assert_eq!(ordered.sections[1].stability, Stability::Static);
}

/// Detector cases shared with the Ruby gem, which compiles the same patterns
/// with Onigmo: each must match (or not) the same way in both.
#[test]
fn detector_cases_shared_with_ruby() {
    #[derive(serde::Deserialize)]
    struct Case {
        detector: Detector,
        text: String,
        matches: bool,
    }
    let cases: Vec<Case> =
        serde_json::from_str(include_str!("golden/detector_cases.json")).unwrap();
    assert!(!cases.is_empty());
    for (i, c) in cases.iter().enumerate() {
        assert_eq!(
            c.detector.matches("case", &c.text).unwrap(),
            c.matches,
            "case {i}: {:?} on {:?}",
            c.detector,
            c.text
        );
    }
}
