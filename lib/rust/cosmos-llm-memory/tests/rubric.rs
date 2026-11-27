//! Active rule entries lowered into a self-check rubric and a tail section.

use cosmos_llm_context::{Position, SectionKind, Stability};
use cosmos_llm_evaluate::rubric::{check_output, CoverageStatus};
use cosmos_llm_memory::{
    rubric_from_snapshot, rubric_section, MemoryEntry, MemoryKind, MemoryStore, VfsStore,
    RUBRIC_LABEL,
};

#[test]
fn only_active_rules_become_rubric_rules() {
    let mut store = VfsStore::in_memory("memory");
    store
        .put(
            &MemoryEntry::new(
                MemoryKind::Rule,
                "No lorem ipsum",
                "Seen in two reviews.\n- Check: no placeholder text on any page.",
            ),
            true,
        )
        .unwrap();
    store
        .put(
            &MemoryEntry::new(MemoryKind::Rule, "Cite every statistic", "")
                .with_description("Each number links its source."),
            true,
        )
        .unwrap();
    store
        .put(
            &MemoryEntry::new(MemoryKind::Rule, "Old rule", "Check: off."),
            false,
        )
        .unwrap();
    store
        .put(
            &MemoryEntry::new(MemoryKind::Feedback, "Tabs", "Indent with tabs."),
            true,
        )
        .unwrap();

    let rubric = rubric_from_snapshot(&store.snapshot().unwrap());
    let ids: Vec<&str> = rubric.rules.iter().map(|r| r.id.as_str()).collect();
    assert_eq!(ids, ["rule_no_lorem_ipsum", "rule_cite_every_statistic"]);
    assert_eq!(rubric.rules[0].assertion, "No lorem ipsum");
    assert_eq!(rubric.rules[0].check, "no placeholder text on any page.");
    assert_eq!(rubric.rules[1].check, "Each number links its source.");

    let section = rubric_section(&rubric).unwrap();
    assert_eq!(section.kind, SectionKind::RulePack);
    assert_eq!(section.position, Position::Tail);
    assert_eq!(section.stability, Stability::Conversation);
    assert_eq!(section.label.as_deref(), Some(RUBRIC_LABEL));
    assert!(section
        .rendered()
        .contains("- `rule_no_lorem_ipsum`: No lorem ipsum"));

    let reply = r#"Done.
<scorecard>{"rows": [
  {"rule": "rule_no_lorem_ipsum", "status": "pass"},
  {"rule": "every statistic now cites a source", "status": "fixed"}]}</scorecard>"#;
    assert_eq!(
        check_output(&rubric, Some(reply)).status,
        CoverageStatus::Pass
    );
}

#[test]
fn no_active_rules_means_no_section() {
    let store = VfsStore::in_memory("memory");
    let rubric = rubric_from_snapshot(&store.snapshot().unwrap());
    assert!(rubric.is_empty());
    assert!(rubric_section(&rubric).is_none());
}
