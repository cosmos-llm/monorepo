# frozen_string_literal: true

require_relative 'test_helper'

# Active rule entries lowered into a self-check rubric and a tail section.
class TestRubric < Minitest::Test
  Memory = Cosmos::Llm::Memory
  MemoryEntry = Memory::MemoryEntry

  def store_with_rules
    store = Memory::MarkdownStore.in_memory('memory')
    body = "Seen in two reviews.\n- Check: no placeholder text on any page."
    store.put(MemoryEntry.create(:rule, 'No lorem ipsum', body), active: true)
    store.put(MemoryEntry.create(:rule, 'Cite every statistic', '').with_description('Each number links its source.'),
              active: true)
    store.put(MemoryEntry.create(:rule, 'Old rule', 'Check: off.'), active: false)
    store.put(MemoryEntry.create(:feedback, 'Tabs', 'Indent with tabs.'), active: true)
    store
  end

  def test_only_active_rules_become_rubric_rules
    rubric = Memory.rubric_from_snapshot(store_with_rules.snapshot)

    assert_equal %w[rule_no_lorem_ipsum rule_cite_every_statistic], rubric.rules.map(&:id)
    assert_equal 'No lorem ipsum', rubric.rules[0].assertion
    assert_equal 'no placeholder text on any page.', rubric.rules[0].check
    assert_equal 'Each number links its source.', rubric.rules[1].check

    section = Memory.rubric_section(rubric)
    assert_equal :rule_pack, section.kind
    assert_equal :tail, section.position
    assert_equal :conversation, section.stability
    assert_equal Memory::RUBRIC_LABEL, section.label
    assert_includes section.rendered, '- `rule_no_lorem_ipsum`: No lorem ipsum'

    reply = <<~TEXT
      Done.
      <scorecard>{"rows": [
        {"rule": "rule_no_lorem_ipsum", "status": "pass"},
        {"rule": "every statistic now cites a source", "status": "fixed"}]}</scorecard>
    TEXT
    assert_equal 'pass', Cosmos::Llm::Evaluate::RubricCoverage.check_output(rubric, reply).status
  end

  def test_the_check_falls_back_to_the_description_then_the_body
    entry = MemoryEntry.create(:rule, 'Plain words', "Check:\nAvoid jargon.")
    rubric = Memory.rubric_from_snapshot(Memory::MemorySnapshot.new(entries: [entry],
                                                                    index: Memory::MemoryIndex.new(active: [entry.id])))

    assert_equal "Check:\nAvoid jargon.", rubric.rules[0].check
  end

  def test_no_active_rules_means_no_section
    rubric = Memory.rubric_from_snapshot(Memory::MarkdownStore.in_memory('memory').snapshot)

    assert_empty rubric
    assert_nil Memory.rubric_section(rubric)
  end
end
