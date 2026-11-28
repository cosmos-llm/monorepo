# frozen_string_literal: true

require_relative 'test_helper'
require 'stringio'
require 'tmpdir'

# The export IRs against the Rust crate's golden files (tests/golden), and
# the exporter behaviour of its tests/export.rs, all offline.
class TestExportGoldens < Minitest::Test
  Observe = Cosmos::Llm::Observe

  def golden(name) = RustCrate.json("tests/golden/#{name}.json")

  def test_trace_events_match_the_rust_golden_ids_included
    events = [
      Observe::TraceEvent.build('run-1', 0, :model_call, 'run-1/1/turn/1', 'text_delta',
                                { 'type' => 'text_delta', 'text' => 'Looking at [REDACTED:local_path]' },
                                timestamp_ms: 1_795_789_845_123),
      Observe::TraceEvent.build('run-1', 1, :tool, 'run-1/tool/call_1', 'tool_call_ready',
                                { 'type' => 'tool_call_ready', 'call_id' => 'call_1', 'name' => 'mcp',
                                  'input' => '[REDACTED:tool_input:mcp]' })
    ]
    json = golden('trace_event')
    assert_equal json, events.map(&:to_h)
    assert_equal json.map { |h| JSON.generate(h) }, events.map(&:to_json), 'same bytes, same key order'
    assert_equal(events, json.map { |h| Observe::TraceEvent.from_h(h) })
  end

  def test_deliveries_round_trip
    json = golden('delivery')
    deliveries = json.map { |h| Observe::Delivery.from_h(h) }
    assert_equal [Observe::Delivery.delivered('a'),
                  Observe::Delivery.dropped('b', Observe::DropReason.rejected('invalid body', status: 400)),
                  Observe::Delivery.dropped('c', Observe::DropReason.retries_exhausted(503, 3)),
                  Observe::Delivery.dropped('d', Observe::DropReason.io('disk full'))], deliveries
    assert_equal json, deliveries.map(&:to_h)
  end

  def test_delivery_state_is_built_the_same_way
    s = Observe::DeliveryState.new
    s.attempt('a').settle(Observe::Delivery.delivered('a'))
    s.attempt('b').attempt('b').settle(Observe::Delivery.dropped('b', Observe::DropReason.transport('timeout')))
    assert_equal golden('delivery_state'), s.to_h
    assert_equal s, Observe::DeliveryState.from_h(golden('delivery_state'))
  end

  def test_feedback_and_its_label
    f = Observe::Feedback.thumbs('run-1', false, 'wrong file').at(1_795_789_845_123)
    assert_equal golden('feedback'), f.to_h
    assert_equal f, Observe::Feedback.from_h(golden('feedback'))
    assert_equal golden('feedback_label'), f.label.to_h
    assert_equal f.label, Observe::FeedbackLabel.from_h(golden('feedback_label'))
    assert_equal '-1.0', JSON.generate(f.to_h['value'])
    assert_equal f.id, f.to_batch.events.first.id
  end

  def test_shadow_outcomes_round_trip
    json = golden('shadow_outcome')
    outcomes = json.map { |h| Observe::ShadowOutcome.from_h(h) }
    assert_equal %i[matched mismatch render_failed], outcomes.map(&:type)
    assert_equal Observe::DiffEntry::MISSING, outcomes[1].diff[1].primary
    assert_equal json, outcomes.map(&:to_h)
  end

  def test_the_transcript_golden
    t = Observe::Transcript.new(run_id: 'run-1')
    t.user('Fix the test, then mail bob@example.com')
    [{ 'type' => 'turn_started', 'turn' => 1 },
     { 'type' => 'thinking_delta', 'text' => '' },
     { 'type' => 'thinking_delta', 'text' => 'Run it ' },
     { 'type' => 'thinking_delta', 'text' => 'first.' },
     { 'type' => 'text_delta', 'text' => 'Running ' },
     { 'type' => 'text_delta', 'text' => 'the tests.' },
     { 'type' => 'tool_call_started', 'call_id' => 'c1', 'name' => 'bash' },
     { 'type' => 'tool_call_ready', 'call_id' => 'c1', 'name' => 'bash', 'input' => { 'command' => 'cargo test' } },
     { 'type' => 'tool_started', 'call_id' => 'c1' },
     { 'type' => 'tool_output_delta', 'call_id' => 'c1', 'chunk' => 'running 3 tests' },
     { 'type' => 'tool_finished', 'call_id' => 'c1',
       'result' => { 'content' => [{ 'type' => 'text', 'text' => 'test result: ok' }], 'is_error' => false } },
     { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'tool_use' } }].each { |e| t.push(e) }
    json = golden('transcript')
    assert_equal json, t.lines
    assert_equal json.map { |l| "#{JSON.generate(l)}\n" }.join, t.to_jsonl
  end
end

# Exporters, offline: Langfuse over a fake transport, shadow mode, JSONL.
class TestExporters < Minitest::Test
  Observe = Cosmos::Llm::Observe

  def batch(count)
    events = Array.new(count) do |seq|
      Observe::TraceEvent.build('run-1', seq, :task_run, 'run-1', 'note', { 'seq' => seq })
    end
    Observe::ExportBatch.masked(Observe::Redactor.builtin, events).first
  end

  # Replays canned responses (or raises a string) and records what was posted.
  class Fake
    attr_reader :posts

    def initialize(*responses)
      @responses = responses
      @posts = []
    end

    def post_json(_path, body)
      @posts << body
      r = @responses.shift || 'no more responses'
      raise IOError, r if r.is_a?(String)

      Observe::Langfuse::Response.new(*r)
    end
  end

  def test_a_207_drops_only_the_failed_event
    b = batch(3)
    ids = b.ids
    fake = Fake.new([207, { 'successes' => [{ 'id' => ids[0], 'status' => 201 }, { 'id' => ids[2], 'status' => 201 }],
                            'errors' => [{ 'id' => ids[1], 'status' => 400, 'message' => 'invalid body' }] }])
    out = Observe::Langfuse::Exporter.new(fake).export(b)
    assert_equal 3, out.size
    assert out[0].delivered? && out[2].delivered?
    assert_equal Observe::Delivery.dropped(ids[1], Observe::DropReason.rejected('invalid body', status: 400)), out[1]
    assert_equal 1, fake.posts.size, 'a 207 is not retried'
  end

  def test_only_429_and_5xx_are_retried
    fake = Fake.new([503, nil], [429, nil], [200, {}])
    exporter = Observe::Langfuse::Exporter.new(fake)
    b = batch(2)
    assert exporter.export(b).all?(&:delivered?)
    assert_equal 3, fake.posts.size
    assert_equal 3, exporter.state.records[b.ids[0]].attempts
    exporter.export(b)
    assert_equal 3, fake.posts.size, 'delivered ids are not sent again'

    bad = Fake.new([401, { 'message' => 'bad key' }])
    assert_equal Observe::DropReason.rejected('bad key', status: 401),
                 Observe::Langfuse::Exporter.new(bad).export(batch(1)).first.reason
    assert_equal 1, bad.posts.size

    down = Observe::Langfuse::Exporter.new(Fake.new([500, nil], [502, nil]), max_attempts: 2)
    assert_equal Observe::DropReason.retries_exhausted(502, 2), down.export(batch(1)).first.reason

    offline = Observe::Langfuse::Exporter.new(Fake.new('connection refused'))
    assert_equal :transport, offline.export(batch(1)).first.reason.type
  end

  def test_the_ingestion_body
    f = Observe::Feedback.thumbs('run-1', true, 'nice').at(1_795_789_845_123)
    item = Observe::Langfuse.ingestion_body(f.to_batch)['batch'].first
    assert_equal 'score-create', item['type']
    assert_equal '2026-11-27T14:30:45.123Z', item['timestamp']
    assert_equal({ 'comment' => 'nice', 'id' => f.id, 'name' => 'user_rating', 'traceId' => 'run-1', 'value' => 1.0 },
                 item['body'])
    assert_equal '1970-01-01T00:00:00.000Z', Observe::Langfuse.iso8601(0)
    assert_equal '2000-02-29T00:00:00.000Z', Observe::Langfuse.iso8601(951_782_400_000)
    event = Observe::Langfuse.ingestion_body(batch(1))['batch'].first
    assert_equal({ 'kind' => 'task_run', 'observationId' => 'run-1', 'seq' => 0 }, event['body']['metadata'])
  end

  # The JSONL mapping with one field renamed: a migration gone wrong.
  class Renamed
    def initialize(inner) = @inner = inner
    def name = 'renamed'
    def export(batch) = @inner.export(batch)

    def render(batch)
      @inner.render(batch).map { |e| e.except('event_type').merge('name' => e['event_type']) }
    end
  end

  def test_shadow_reports_a_changed_mapping_and_sends_nothing_to_the_candidate
    primary = Observe::MemoryExporter.new
    candidate = Observe::MemoryExporter.new
    shadow = Observe::Shadow.new(primary, Renamed.new(candidate))
    assert shadow.export(batch(2)).all?(&:delivered?)
    assert_equal 2, primary.events.size
    assert_equal 0, candidate.export_calls, 'dual mode never sends'
    outcome = shadow.outcomes.first
    assert_equal :mismatch, outcome.type
    assert_equal %w[/0/event_type /0/name /1/event_type /1/name], outcome.diff.map(&:path)

    done = Observe::Shadow.new(primary, Renamed.new(candidate), mode: :candidate)
    done.export(batch(1))
    assert_equal 1, candidate.events.size
    assert_equal 1, primary.export_calls
  end

  def test_a_failing_render_is_reported_not_raised
    broken = Object.new
    def broken.render(_batch) = raise(ArgumentError, 'no mapping for score')
    outcome = Observe::Shadow.new(Observe::MemoryExporter.new, broken).compare(batch(1))
    assert_equal({ 'type' => 'render_failed', 'side' => 'candidate', 'message' => 'no mapping for score' },
                 outcome.to_h)
  end

  def test_feedback_goes_through_every_exporter
    a = Observe::MemoryExporter.new(name: 'a')
    b = Observe::MemoryExporter.new(name: 'b')
    hub = Observe::ExportHub.new.with(a).with(b)
    report = hub.record_feedback(Observe::Feedback.new(run_id: 'run-1', value: 1,
                                                       reason: 'token ghp_0123456789abcdefghijklmnopqrstuvwxyzAB'))
    assert_equal %w[a b], report.map(&:first)
    [a, b].each do |m|
      assert_equal 'token [REDACTED:github]', m.events.first.body['reason']
      assert_equal 1.0, m.events.first.body['value']
    end
    assert_equal Observe::Feedback.thumbs('run-1', false).id, Observe::Feedback.thumbs('run-1', true).id
  end

  def test_a_hub_keeps_a_raising_exporter_out_of_the_run
    raising = Object.new
    def raising.name = 'raising'
    def raising.export(_batch) = raise(IOError, 'boom')
    report = Observe::ExportHub.new.with(raising).export(batch(2))
    assert_equal(%i[io io], report.first.last.map { |d| d.reason.type })
  end

  def test_the_jsonl_header_is_first_and_ids_are_not_written_twice
    out = Observe::JsonlExporter.new(StringIO.new)
    b = batch(2)
    out.export(b)
    out.export(b)
    lines = out.io.string.lines(chomp: true)
    assert_equal 3, lines.size
    assert_equal '{"type":"header","schema":"cosmos-llm-trace","v":1}', lines.first
    assert_equal 0, Observe::TraceEvent.from_h(JSON.parse(lines[1])).seq
  end

  def test_a_write_error_is_a_drop_not_a_raise
    broken = Object.new
    def broken.write(_text) = raise(IOError, 'disk full')
    d = Observe::JsonlExporter.new(broken).export(batch(1)).first
    assert_equal Observe::DropReason.io('disk full'), d.reason
  end

  def test_appending_to_a_file_writes_one_header
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'trace.jsonl')
      2.times { Observe::JsonlExporter.append(path).tap { |e| e.export(batch(1)) }.close }
      lines = File.readlines(path, chomp: true)
      assert_equal 3, lines.size
      assert_includes lines.first, '"header"'
      assert_equal lines[1], lines[2], 'a reader deduplicates on the stable id'
    end
  end

  def test_masked_batches_redact_every_body_string
    e = Observe::TraceEvent.build('r', 0, :task_run, 'r', 'note', { 'text' => 'mail bob@example.com', 'n' => 1 })
    b, counts = Observe::ExportBatch.masked(Observe::Redactor.builtin, [e])
    assert_equal 'mail [REDACTED:email]', b.events.first.body['text']
    assert_equal 1, counts['email']
    assert_raises(NoMethodError) { Observe::ExportBatch.new([e]) }
  end
end

# A run's events become a redacted trace.
class TestTraceBuilder < Minitest::Test
  Observe = Cosmos::Llm::Observe

  def run_events
    [{ 'type' => 'turn_started', 'turn' => 1 },
     { 'type' => 'text_delta', 'text' => 'Mailing bob@exa' },
     { 'type' => 'text_delta', 'text' => 'mple.com now' },
     { 'type' => 'tool_call_started', 'call_id' => 'c1', 'name' => 'mcp__crm__send' },
     { 'type' => 'tool_call_ready', 'call_id' => 'c1', 'name' => 'mcp__crm__send',
       'input' => { 'to' => 'bob@example.com', 'body' => 'salary is 1' } },
     { 'type' => 'tool_started', 'call_id' => 'c1' },
     { 'type' => 'tool_finished', 'call_id' => 'c1',
       'result' => { 'content' => [{ 'type' => 'text', 'text' => 'sent to bob@example.com' }], 'is_error' => false } },
     { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'tool_use' } }]
  end

  def build(events = run_events)
    t = Observe::TraceBuilder.new('run-1')
    events.each { |e| t.push(e) }
    t.take_batch
  end

  def test_re_exporting_a_run_gives_the_same_ids
    first = build
    second = build
    assert_equal first.ids, second.ids
    memory = Observe::MemoryExporter.new
    memory.export(first)
    memory.export(second)
    assert_equal first.size, memory.events.size
  end

  def test_nothing_unredacted_reaches_the_file
    out = Observe::JsonlExporter.new(StringIO.new)
    assert out.export(build).all?(&:delivered?)
    text = out.io.string
    refute_includes text, 'bob@example.com'
    refute_includes text, 'salary'
    refute_includes text, 'crm', 'unlisted tool names are not echoed'
    assert_includes text, 'Mailing [REDACTED:email] now', 'the split address was merged before redaction'
  end

  # The Rust trace.rs unit test: observations follow turns, tools and attempts.
  def test_observations_follow_turns_tools_and_attempts
    b = build([{ type: :turn_started, turn: 1 }, { type: :text_delta, text: 'a' }, { type: :text_delta, text: 'b' },
               { type: :tool_call_ready, call_id: 'c1', name: 'read', input: { path: '/home/eve/notes' } },
               { type: :tool_finished, call_id: 'c1',
                 result: { content: [{ type: 'text', text: 'ok' }], is_error: false } },
               { type: :turn_started, turn: 1 }])
    assert_equal %w[run-1/1/turn/1 run-1/1/turn/1 run-1/tool/c1 run-1/tool/c1 run-1/2/turn/1],
                 b.events.map(&:observation_id)
    assert_equal 'ab', b.events[1].body['text']
    assert_equal :tool, b.events[2].kind
    assert_equal '[REDACTED:local_path]', b.events[2].body['input']['path']
  end

  def test_the_same_event_has_the_rust_id
    t = Observe::TraceBuilder.new('run-1').without_clock
    t.push('type' => 'text_delta', 'text' => 'Looking at /home/eve/x')
    e = t.take_batch.events.first
    assert_equal RustCrate.json('tests/golden/trace_event.json').first['id'], e.id
    assert_nil e.timestamp_ms
  end

  def test_an_injected_clock_stamps_events
    t = Observe::TraceBuilder.new('run-1', clock: -> { 42 })
    t << { 'type' => 'turn_started', 'turn' => 1 }
    assert_equal 42, t.take_batch.events.first.timestamp_ms
  end
end
