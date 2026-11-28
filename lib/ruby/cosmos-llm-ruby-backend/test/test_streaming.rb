# frozen_string_literal: true

require_relative 'test_helper'

# The framer, the path scanner and the tool-name map. Ports the Rust
# framer and partial_args unit tests.
class TestStreaming < Minitest::Test
  B = Cosmos::Llm::Backend
  X = B::PartialArgsFieldExtractor

  def all(input)
    f = B::JsonLines.new
    f.push(input) + f.finish
  end

  def test_a_pretty_printed_frame_across_five_lines_is_one_frame
    input = "{\n  \"type\": \"result\",\n  \"usage\": {\"input_tokens\": 3},\n  \"ok\": true\n}\n"
    assert_equal 5, input.lines.size
    assert_equal [B::Frame.json('type' => 'result', 'usage' => { 'input_tokens' => 3 }, 'ok' => true)], all(input)
  end

  def test_a_broken_frame_replays_its_lines
    # The first line opens a value the second (a complete frame) seems to
    # fill; the third breaks it. Both frames must survive.
    input = "{\"truncated\":\n{\"type\":\"a\"}\ngarbage\n{\"type\":\"b\"}\n"
    assert_equal [B::Frame.text('{"truncated":'), B::Frame.json('type' => 'a'), B::Frame.text('garbage'),
                  B::Frame.json('type' => 'b')], all(input)
  end

  def test_an_unfinished_frame_at_eof_replays
    assert_equal [B::Frame.text('{"a": [1,'), B::Frame.json('b' => 2)], all("{\"a\": [1,\n{\"b\":2}")
  end

  def test_reassembly_is_bounded
    input = "[\n#{"1,\n" * (B::MAX_PENDING_LINES + 10)}{\"after\": true}\n"
    assert_equal B::Frame.json('after' => true), all(input).last
  end

  def test_utf8_split_across_reads_is_kept
    bytes = "{\"t\":\"é\"}\n".b
    f = B::JsonLines.new
    assert_equal [B::Frame.json('t' => 'é')], f.push(bytes[0, 7]) + f.push(bytes[7..])
  end

  def test_a_last_line_without_a_newline_is_framed_at_finish
    f = B::JsonLines.new
    assert_empty f.push('{"type":')
    assert_equal [B::Frame.json('type' => 'a'), B::Frame.text('not json')], f.push(" \"a\"}\nnot json\n")
    assert_empty f.push("{\n  \"type\": \"b\"\n")
    assert_empty f.push('}')
    assert_equal [B::Frame.json('type' => 'b')], f.finish
  end

  def test_json_prefixes
    { '{"a":-' => :incomplete, '{"a":1e+' => :incomplete, '{"a":tr' => :incomplete, '{"a":"x\u12' => :incomplete,
      '{"a":01' => :invalid, '{"a":"x\q' => :invalid, '{"a":1}}' => :invalid, '{"a":1 2' => :invalid,
      '{"a":{"b":[]' => :incomplete, '12' => :complete }.each do |text, state|
      assert_equal state, B::JsonPrefix.parse(text).first, text
    end
  end

  ARGS = '{"file_path": "/tmp/a \"b\"\\\\cé😀.rs", "content": "x\"y", "n": 1}'
  DECODED = '/tmp/a "b"\\cé😀.rs'

  def feed(x, parts)
    parts.each_with_index.flat_map { |p, i| x.push(p).map { |h| [i, h] } }
  end

  def closing_quote = ARGS.index('", "content"')

  def test_args_fixture_is_the_rust_one
    assert_equal DECODED, JSON.parse(ARGS)['file_path']
  end

  def test_emits_once_after_the_closing_quote_at_every_two_way_split
    q = closing_quote
    (0..ARGS.length).each do |i|
      hits = feed(X.for_write_tool('Write'), [ARGS[0...i], ARGS[i..]])
      assert_equal 1, hits.size, "split at #{i}"
      assert_equal DECODED, hits[0][1].value
      assert_equal(i <= q ? 1 : 0, hits[0][0], "split at #{i}")
    end
  end

  def test_emits_once_at_every_three_way_split
    q = closing_quote
    (0..ARGS.length).each do |i|
      (i..ARGS.length).each do |j|
        hits = feed(X.new(%w[file_path n]), [ARGS[0...i], ARGS[i...j], ARGS[j..]])
        assert_equal 1, hits.size, "split at #{i},#{j}"
        part = if q < i then 0
               elsif q < j then 1
               else 2
               end
        assert_equal part, hits[0][0], "split at #{i},#{j}"
        assert_equal DECODED, hits[0][1].value
      end
    end
  end

  def test_stays_silent_without_a_closing_quote
    x = X.for_write_tool('edit')
    assert_empty x.push('{"file_path": "/tmp/half')
    refute x.done?
  end

  def test_ignores_nested_and_non_string_values
    x = X.new(['path'])
    assert_empty x.push('{"opts": {"path": "nested"}, "path": 3, "other": "path"}')
    assert x.done?
  end

  def test_a_late_key_still_resolves
    x = X.for_write_tool('write_file')
    assert_equal 'late.txt', x.push('{"content": "a, \"path\": \"no\"", "path": "late.txt"}')[0].value
  end

  def test_gives_up_on_non_objects_and_long_values
    x = X.new(['path'])
    assert_empty x.push('["path", "x"]')
    assert x.done?
    assert_empty X.new(['path']).push(%({"path": "#{'a' * (X::MAX_VALUE_CHARS + 1)}"}))
    assert_nil X.for_write_tool('bash')
  end

  def test_tool_names
    map = B::ToolNameMap.builtin
    assert_equal 'bash', map.canonical('Bash')
    assert_equal 'bash', map.canonical('run_shell_command')
    assert_equal 'multi_edit', map.canonical('MultiEdit')
    assert_equal 'mcp__crm__find', map.canonical('mcp__crm__find')
    assert_equal 'Bash', B::ToolNameMap.empty.canonical('Bash')
    src = RustCrate.json('data/tool_names.json')
    assert_equal src, B::ToolNameMap.from_h(src).to_h
  end

  def test_protocol_formats_have_normalizers
    assert_raises(B::UnsupportedFormat) { B::Normalize.for_format(:nope, backend: 'x') }
    assert_kind_of B::AcpStream, B::Normalize.for_format(:acp_json_rpc, backend: 'x')
    assert_kind_of B::CodexAppStream, B::Normalize.for_format(:codex_app_server, backend: 'x')
    assert_kind_of B::PiStream, B::Normalize.for_format(:pi_rpc, backend: 'x')
  end

  def test_interrupt_ends_the_open_turn
    n = B::Normalize.for_format(:gemini_stream_json, backend: 'gemini')
    n.feed(B::Frame.json('type' => 'message', 'role' => 'assistant', 'content' => 'Hi'))
    assert_equal [{ 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'interrupted' } }], n.interrupt
    assert_empty n.finish
  end
end
