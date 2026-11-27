//! Active `rule` entries as a self-check rubric.
//!
//! A verified rule in memory is something the model should check its own
//! output against. [`rubric_from_snapshot`] lowers the active rules into a
//! `cosmos_llm_evaluate::rubric::Rubric`, and [`rubric_section`] renders
//! that as a [`SectionKind::RulePack`] prompt section at the tail of the
//! plan, where it binds most. The checker that audits the model's scorecard
//! is `cosmos_llm_evaluate::rubric::check`.

use cosmos_llm_context::{Position, PromptSection, SectionKind, Stability};
use cosmos_llm_evaluate::rubric::{Rubric, RubricRule};

use crate::entry::MemoryKind;
use crate::store::MemorySnapshot;

/// The label the rubric section carries in digests and drift reports.
pub const RUBRIC_LABEL: &str = "rubric";

/// The active `rule` entries of `snapshot`, in index order, as a rubric.
///
/// Each rule's id is the entry id and its assertion is the entry name. Its
/// check is the body's `Check:` line when there is one, else the
/// description, else the body.
///
/// ```
/// use cosmos_llm_memory::{rubric_from_snapshot, MemoryEntry, MemoryKind, MemoryIndex, MemorySnapshot};
///
/// let rule = MemoryEntry::new(MemoryKind::Rule, "No lorem ipsum", "Applies to all pages.\nCheck: no placeholder text.");
/// let index = MemoryIndex::new([rule.id.clone()]);
/// let rubric = rubric_from_snapshot(&MemorySnapshot::new(vec![rule], index));
/// assert_eq!(rubric.rules[0].id, "rule_no_lorem_ipsum");
/// assert_eq!(rubric.rules[0].check, "no placeholder text.");
/// ```
pub fn rubric_from_snapshot(snapshot: &MemorySnapshot) -> Rubric {
    let rules = snapshot
        .active()
        .into_iter()
        .filter(|e| e.kind == MemoryKind::Rule)
        .map(|e| {
            let check_line = e.body.lines().find_map(|l| {
                let l = l.trim().trim_start_matches(['-', '*']).trim_start();
                l.strip_prefix("Check:")
                    .or_else(|| l.strip_prefix("check:"))
                    .map(str::trim)
            });
            let check = match check_line {
                Some(c) if !c.is_empty() => c.to_owned(),
                _ if !e.description.trim().is_empty() => e.description.trim().to_owned(),
                _ => e.body.trim().to_owned(),
            };
            RubricRule::new(e.id.clone(), e.name.trim()).check(check)
        })
        .collect();
    Rubric::new(rules)
}

/// `rubric` as a [`SectionKind::RulePack`] section at [`Position::Tail`]
/// with [`Stability::Conversation`], labelled [`RUBRIC_LABEL`], or `None`
/// for an empty rubric.
pub fn rubric_section(rubric: &Rubric) -> Option<PromptSection> {
    let text = rubric.prompt_text();
    (!text.is_empty()).then(|| {
        PromptSection::text(SectionKind::RulePack, text)
            .with_stability(Stability::Conversation)
            .with_position(Position::Tail)
            .with_label(RUBRIC_LABEL)
    })
}
