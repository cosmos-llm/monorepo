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
end
