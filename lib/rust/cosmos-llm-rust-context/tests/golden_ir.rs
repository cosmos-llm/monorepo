//! Golden-file round trips for the prompt IRs, through JSON and TrongoScript.
//!
//! Set `COSMOS_BLESS=1` to regenerate the `.trongo` files from the expected
//! values.

use std::fmt::Debug;

use cosmos_llm_context::{
    CacheDrift, CacheHint, DriftReason, Position, ProfilePredicate, PromptPlan, PromptSection,
    RunProfile, SectionKind, Stability, TokenCounts,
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
