# frozen_string_literal: true

require_relative 'test_helper'

# Ids, front matter and entry files, checked against values the Rust code
# produces.
class TestEntry < Minitest::Test
  Memory = Cosmos::Llm::Memory
  MemoryEntry = Memory::MemoryEntry

  # Produced by the Rust crate's `mint_id` (copied verbatim into a scratch
  # binary), so a change on either side shows up here.
  RUST_IDS = {
    '设计师' => 'user_n1pj99co',
    '工程师' => 'user_n1tyjla3',
    '' => 'user_nztntfp',
    '😀' => 'user_n1kdnhdk',
    'Café au lait' => 'user_caf_au_lait',
    '  Senior Rust dev! ' => 'user_senior_rust_dev',
    'Ünïcödé' => 'user_n_c_d',
    'İstanbul' => 'user_i_stanbul',
    'ẞig' => 'user_ig',
    '日本語のテスト' => 'user_n1d6iojf',
    'x' => 'user_x',
    'ΣΑΣ' => 'user_n1y63oj2',
    [0x61, 0x301].pack('U*') => 'user_a', # a, combining acute
    [0x4B, 0x212A, 0x65, 0x6C, 0x76, 0x69, 0x6E].pack('U*') => 'user_kkelvin', # K, KELVIN SIGN, elvin
    '--a  b--' => 'user_a_b'
  }.freeze

  def test_mint_id_matches_rust_byte_for_byte
    RUST_IDS.each { |name, id| assert_equal id, Memory.mint_id(:user, name), name.inspect }
  end

  def test_a_non_ascii_name_gets_a_stable_hash_id
    a = Memory.mint_id(:user, '设计师')
    assert a.start_with?('user_n')
    assert_equal a, Memory.mint_id('user', '设计师')
    refute_equal a, Memory.mint_id(:user, '工程师')
    refute_equal a, Memory.mint_id(:user, '')
    assert Memory.valid_id?(a)
  end

  def test_fnv_matches_the_open_design_recipe
    h = [0x8BBE, 0x8BA1, 0x5E08].reduce(0x811c9dc5) { |acc, u| ((acc ^ u) * 0x01000193) & 0xffffffff }
    assert_equal h, Memory.fnv1a_utf16('设计师')
    # An emoji is two UTF-16 code units.
    single = ((0x811c9dc5 ^ 0x1F600) * 0x01000193) & 0xffffffff
    refute_equal single, Memory.fnv1a_utf16('😀')
  end

  def test_slug_is_cut_to_the_maximum
    assert_equal 'user_'.length + 48, Memory.mint_id(:user, 'x' * 100).length
    assert_equal 'feedback_tabs_not_spaces', MemoryEntry.create(:feedback, 'Tabs, not spaces').id
  end

  def test_valid_ids
    assert Memory.valid_id?('user_role')
    assert Memory.valid_id?('prefer-irs-and-trongoscript')
    refute Memory.valid_id?('../etc/passwd')
    refute Memory.valid_id?('MEMORY')
    refute Memory.valid_id?('')
    refute Memory.valid_id?('a' * 97)
    refute Memory.valid_id?('a b')
  end

  def test_front_matter_reads_nested_and_quoted_values
    text = "---\nname: a\ndescription: \"x: y\"\nmetadata:\n  type: feedback\n  modified: 2026-10-27T18:08:54.990Z\n" \
           "note: 'it''s'\n---\n\nBody here.\n"
    fields, body = Memory::FrontMatter.parse(text)
    assert_equal({ 'description' => 'x: y', 'metadata.modified' => '2026-10-27T18:08:54.990Z',
                   'metadata.type' => 'feedback', 'name' => 'a', 'note' => "it's" }, fields)
    assert_equal 'Body here.', body
  end

  def test_no_front_matter_is_all_body
    assert_equal [{}, 'just text'], Memory::FrontMatter.parse("just text\n")
    assert_equal [{}, "---\nname: never closed"], Memory::FrontMatter.parse("---\nname: never closed\n")
    assert_equal [{}, ''], Memory::FrontMatter.parse('')
    assert_equal [{ 'name' => 'x' }, 'b'], Memory::FrontMatter.parse("\u{feff}---\r\nname: x\r\n---\r\nb\r\n")
  end

  def test_render_round_trips_awkward_values
    fields = [%w[name true], ['description', 'a: b # c'], ['metadata.x', '- dash'], %w[other 42],
              ['metadata.y', ''], %w[f 1e5], ['g', '.5'], %w[h inf], ['i', "tab\there"], ['j', ' pad']]
    text = Memory::FrontMatter.render(fields, 'Body')
    back, body = Memory::FrontMatter.parse(text)
    assert_equal 'Body', body
    fields.each { |k, v| assert_equal v, back[k], k }
  end

  def test_render_quotes_exactly_as_rust
    text = Memory::FrontMatter.render([%w[name true], ['description', 'a: b # c'], ['metadata.x', '- dash'],
                                       %w[other 42], ['metadata.y', ''], %w[plain hello]], "Body\n")
    assert_equal "---\nname: \"true\"\ndescription: \"a: b # c\"\nmetadata:\n  x: \"- dash\"\n  y: \"\"\n" \
                 "other: \"42\"\nplain: hello\n---\n\nBody\n", text
  end

  def test_unknown_type_and_source_are_refused
    assert_raises(Memory::InvalidEntryError) { MemoryEntry.from_markdown('a', "---\ntype: mood\n---\n") }
    error = assert_raises(Memory::InvalidEntryError) { MemoryEntry.from_markdown('a', "---\nsource: rumor\n---\n") }
    assert_equal "unknown source 'rumor'", error.message
  end

  def test_defaults_when_front_matter_is_thin
    e = MemoryEntry.from_markdown('some-id', "Just a body.\n")
    assert_equal :user, e.kind
    assert_equal 'some-id', e.name
    assert_equal 'Just a body.', e.body
    assert_nil e.updated_at
  end

  def test_markdown_round_trip_of_a_plain_entry
    e = MemoryEntry.create(:feedback, 'Tabs', "Indent with tabs.\n\nAlways.").with_description("line\none")
                   .with_source(:llm).touched(Time.at(1_795_789_845, 123, :millisecond))
    text = e.to_markdown
    assert_equal "---\nname: Tabs\ndescription: line one\ntype: feedback\nsource: llm\n" \
                 "updated_at: 2026-11-27T14:30:45.123Z\n---\n\nIndent with tabs.\n\nAlways.\n", text
    assert_equal e.with_description('line one'), MemoryEntry.from_markdown(e.id, text)
  end

  def test_a_claude_code_entry_keeps_its_metadata_block
    text = RustCrate.read("#{RustCrate::CLAUDE_CODE}/prefer-small-commits.md")
    e = MemoryEntry.from_markdown('prefer-small-commits', text)
    assert_equal :feedback, e.kind
    assert_equal '2026-10-27T18:08:54.990Z', e.updated_at
    assert_equal({ 'metadata.node_type' => 'memory',
                   'metadata.originSessionId' => '00000000-0000-4000-8000-000000000001' }, e.extra)
    written = e.to_markdown
    assert_includes written, "metadata:\n  modified: 2026-10-27T18:08:54.990Z\n  node_type: memory\n"
    refute_match(/^type:/, written)
    assert_equal e, MemoryEntry.from_markdown(e.id, written)
  end
end
