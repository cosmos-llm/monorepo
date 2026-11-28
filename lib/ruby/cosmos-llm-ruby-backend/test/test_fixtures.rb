# frozen_string_literal: true

require_relative 'test_helper'

# The Rust crate's golden fixtures: a recorded stream from each CLI
# (tests/fixtures/<backend>/<name>.jsonl), and the AgentEvents it must
# normalize to (<name>.events.json). Both languages read the same files, so
# they normalize identically.
class TestFixtures < Minitest::Test
  B = Cosmos::Llm::Backend
  ROOT = RustCrate.path('tests/fixtures')

  def fixtures
    Dir.glob(File.join(ROOT, '*', '*.jsonl')).map { |path| [File.basename(File.dirname(path)), path] }
  end

  def normalize(backend, path)
    spec = B::Registry.builtin[backend]
    B::Normalize.normalize_all(spec.stream_format, File.binread(path), backend: backend)
  end

  def load(backend, name) = normalize(backend, File.join(ROOT, backend, "#{name}.jsonl"))

  def turn_ends(events) = events.select { |e| e['type'] == 'turn_finished' }.map { |e| e['stop']['type'] }

  def test_every_fixture_normalizes_to_its_expected_events
    all = fixtures
    assert_operator all.size, :>=, 6
    all.each do |backend, path|
      expected = JSON.parse(File.read(path.sub(/\.jsonl\z/, '.events.json')))
      assert_equal expected, normalize(backend, path), path
    end
  end

  def test_a_subagent_result_does_not_end_the_parent_turn
    events = load('claude', 'partial-tool-subagent')
    assert_equal %w[tool_use end_turn], turn_ends(events)
    refute(events.any? { |e| e['type'] == 'text_delta' && e['text'].include?('sub-agent') })
    usage = events.index { |e| e['type'] == 'usage' }
    last_end = events.rindex { |e| e['type'] == 'turn_finished' }
    assert_operator usage, :<, last_end
  end

  def test_streamed_text_and_tools_are_not_repeated_by_the_wrapper
    events = load('claude', 'partial-tool-subagent')
    of_type = ->(type) { events.select { |e| e['type'] == type } }
    assert_equal(['Writing it.', 'Created hello.txt.'], of_type.call('text_delta').map { _1['text'] })
    assert_equal 1, of_type.call('tool_call_ready').size
    # The write's target path was announced once, mid-stream.
    assert_equal(['/w/hello.txt'], of_type.call('tool_call_target').map { _1['path'] })
  end

  def test_a_turn_with_no_stop_reason_ends_at_the_result
    assert_equal %w[tool_use end_turn], turn_ends(load('claude', 'legacy-no-partial'))
  end

  def test_feeding_byte_by_byte_gives_the_same_events
    fixtures.each do |backend, path|
      spec = B::Registry.builtin[backend]
      n = B::Normalize.for_format(spec.stream_format, backend: backend)
      reader = B::JsonLines.new
      events = File.binread(path).each_char.flat_map { |c| reader.push(c).flat_map { n.feed(_1) } }
      events.concat(reader.finish.flat_map { n.feed(_1) })
      events.concat(n.finish) unless n.errored?
      assert_equal normalize(backend, path), events, path
    end
  end

  def test_raw_frames_are_sent_only_when_asked
    stream = File.binread(File.join(ROOT, 'claude', 'legacy-no-partial.jsonl'))
    events = B::Normalize.normalize_all(:claude_stream_json, stream, backend: 'claude', emit_raw: true)
    raws = events.select { |e| e['type'] == 'raw' }
    assert_equal [{ 'type' => 'raw', 'source' => 'claude', 'value' => 'debug: a log line the CLI printed on stdout' }],
                 raws
  end
end
