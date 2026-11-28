# frozen_string_literal: true

require_relative 'test_helper'

# The Rust crate's JSON golden files load into the same values the Rust
# fixtures build, and serialize back to the same JSON.
class TestGolden < Minitest::Test
  Memory = Cosmos::Llm::Memory

  def check(rel, klass, value)
    json = RustCrate.json("tests/golden/#{rel}.json")
    loaded = json.is_a?(Array) ? json.map { |h| klass.from_h(h) } : klass.from_h(json)
    assert_equal value, loaded, "#{rel}: golden differs from the fixture"
    back = loaded.is_a?(Array) ? loaded.map(&:to_h) : loaded.to_h
    assert_equal json, back, "#{rel}: json round trip"
    assert_equal json, JSON.parse(JSON.generate(back)), "#{rel}: to_json"
  end

  def entries
    tabs = Memory::MemoryEntry.create(:feedback, 'Tabs, not spaces', 'Indent with tabs.')
                              .with_description('indentation preference').with_source(:llm)
                              .touched(Time.at(1_795_789_845, 123, :millisecond))
    claude = Memory::MemoryEntry.from_markdown(
      'staging-dashboard', RustCrate.read("#{RustCrate::CLAUDE_CODE}/staging-dashboard.md")
    )
    [tabs, claude]
  end

  def test_memory_entry
    check('memory_entry', Memory::MemoryEntry, entries)
  end

  def test_memory_index
    check('memory_index', Memory::MemoryIndex, Memory::MemoryIndex.new(active: %w[feedback_tabs_not_spaces
                                                                                  staging-dashboard]))
  end

  def test_memory_config
    check('memory_config', Memory::MemoryConfig, Memory::MemoryConfig.new)
  end

  def test_render_options
    check('render_options', Memory::RenderOptions, Memory::RenderOptions.new(order: %i[profile feedback rule]))
  end

  def test_memory_snapshot
    snap = Memory::MemorySnapshot.new(entries: entries, index: Memory::MemoryIndex.new(active: ['staging-dashboard']),
                                      warnings: ["weird.md: skipped, unknown type 'mood'"])
    check('memory_snapshot', Memory::MemorySnapshot, snap)
  end

  Extract = Memory::Extract

  def drafts
    [Extract::MemoryEntryDraft.new(kind: :feedback, name: 'Short replies', description: 'Keep replies brief',
                                   body: 'The user wants short replies.'),
     Extract::MemoryEntryDraft.new(kind: :reference, name: 'PAY board',
                                   body: 'Bugs are tracked on the Linear board PAY.')]
  end

  def test_memory_entry_draft
    check('memory_entry_draft', Extract::MemoryEntryDraft, drafts)
  end

  def test_extraction_input
    input = Extract::ExtractionInput.new(user_message: 'I lead the payments team.').in_conversation('conv-1')
                                    .with_reply('Noted.')
    check('extraction_input', Extract::ExtractionInput, input)
    assert_equal 64, input.key.length
    refute_equal input.key, input.in_conversation('conv-2').key
  end

  def test_extraction_attempt
    attempts = [
      Extract::ExtractionAttempt.new(key: 'ab12', conversation_id: 'conv-1', user_preview: 'thanks!',
                                     outcome: Extract::Skipped.new(reason: :already_extracted)),
      Extract::ExtractionAttempt.new(
        key: 'cd34', conversation_id: 'conv-1', mode: :write, user_preview: 'Please keep replies short.',
        usage: Cosmos::Llm::Usage.new(prompt_tokens: 420, completion_tokens: 38),
        outcome: Extract::Succeeded.new(proposed: drafts, written: %w[feedback_short_replies reference_pay_board],
                                        dropped: Extract::DropCounts.new(invalid: 1, known: 2))
      ),
      Extract::ExtractionAttempt.new(
        user_preview: 'Why does this fail?',
        outcome: Extract::Failed.new(failure: :truncated,
                                     message: Cosmos::Llm::Predict::TruncatedError.new(max_tokens: 256).message)
      )
    ]
    check('extraction_attempt', Extract::ExtractionAttempt, attempts)
    assert_equal %i[skipped succeeded failed], attempts.map(&:status)
    assert_raises(ArgumentError) { Extract::ExtractionAttempt.from_h('v' => 1, 'mode' => 'propose', 'status' => 'odd') }
  end
end
