# frozen_string_literal: true

require_relative 'test_helper'

# The AG-UI encoder against the Rust tests in
# cosmos-llm-agent-core/tests/ag_ui.rs, and its Rack SSE body.
class TestAgUi < Minitest::Test
  AgUi = Cosmos::Llm::Observe::AgUi

  RUBY_ROOT = File.expand_path('../..', __dir__)
  RUST_ROOT = File.expand_path('../rust', RUBY_ROOT)
  GOLDEN = File.join(RUST_ROOT, 'cosmos-llm-agent-core/tests/golden/ag_ui_run.json')
  RUST_EVENTS = File.join(RUST_ROOT, 'cosmos-llm-rust-tool/src/events.rs')

  def usage(tokens)
    { 'prompt_tokens' => tokens, 'completion_tokens' => 5, 'total_tokens' => tokens + 5, 'cache_read_tokens' => 0,
      'cache_write_tokens' => 0, 'reasoning_tokens' => 0, 'steps' => 1 }
  end

  def timeline
    { 'schema_version' => 1, 'marks' => { 'run_start' => 0, 'run_end' => 3_205_000 }, 'last_phase' => 'finalize',
      'last_event_us' => 3_205_000 }
  end

  # The Rust test's recorded run, with the defaults serde fills in written
  # out (the approval's +read_only+), as Tool::Loop writes them.
  def recorded_run
    write = { 'file_path' => 'a.md', 'content' => 'hi' }
    [
      { 'type' => 'turn_started', 'turn' => 1 },
      { 'type' => 'thinking_delta', 'text' => 'Need the file.' },
      { 'type' => 'text_delta', 'text' => 'Let me ' },
      { 'type' => 'text_delta', 'text' => 'look.' },
      { 'type' => 'tool_call_started', 'call_id' => 'call_1', 'name' => 'write' },
      { 'type' => 'tool_call_args_delta', 'call_id' => 'call_1', 'delta' => '{"file_path":"a.md"' },
      { 'type' => 'tool_call_target', 'call_id' => 'call_1', 'path' => 'a.md' },
      { 'type' => 'tool_call_args_delta', 'call_id' => 'call_1', 'delta' => ',"content":"hi"}' },
      { 'type' => 'tool_call_ready', 'call_id' => 'call_1', 'name' => 'write', 'input' => write },
      { 'type' => 'approval_requested',
        'request' => { 'call_id' => 'call_1', 'tool' => 'write', 'input' => write,
                       'hints' => { 'read_only' => false, 'destructive' => true } } },
      { 'type' => 'approval_resolved', 'call_id' => 'call_1', 'decision' => { 'type' => 'allow' } },
      { 'type' => 'tool_started', 'call_id' => 'call_1' },
      { 'type' => 'tool_output_delta', 'call_id' => 'call_1', 'chunk' => 'writing' },
      { 'type' => 'tool_finished', 'call_id' => 'call_1',
        'result' => { 'content' => [{ 'type' => 'text', 'text' => 'wrote a.md' }], 'is_error' => false,
                      'display' => { 'path' => 'a.md' } } },
      { 'type' => 'usage', 'turn' => usage(10), 'total' => usage(10) },
      { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'tool_use' } },
      { 'type' => 'turn_started', 'turn' => 2 },
      { 'type' => 'tool_call_started', 'call_id' => 'call_2', 'name' => 'ask_user' },
      { 'type' => 'tool_call_ready', 'call_id' => 'call_2', 'name' => 'ask_user',
        'input' => { 'prompt' => 'Which palette?' } },
      { 'type' => 'input_requested',
        'request' => { 'id' => 'call_2', 'kind' => 'choice', 'prompt' => 'Which palette?',
                       'schema' => { 'type' => 'string', 'enum' => %w[dusk neon] }, 'scope' => 'conversation',
                       'on_timeout' => 'abort' } },
      { 'type' => 'input_resolved', 'request_id' => 'call_2',
        'response' => { 'values' => 'dusk', 'responded_by' => 'user' } },
      { 'type' => 'tool_finished', 'call_id' => 'call_2',
        'result' => { 'content' => [{ 'type' => 'text', 'text' => 'dusk' }], 'is_error' => false } },
      { 'type' => 'input_delivered', 'text' => 'and make it short' },
      { 'type' => 'text_delta', 'text' => 'Done.' },
      { 'type' => 'usage', 'turn' => usage(20), 'total' => usage(30) },
      { 'type' => 'turn_finished', 'turn' => 2, 'stop' => { 'type' => 'end_turn' } },
      { 'type' => 'run_verdict', 'verdict' => { 'completion' => { 'type' => 'done' } } },
      { 'type' => 'timeline', 'timeline' => timeline }
    ]
  end

  def encode_all(events, thread = 't', run = 'r', **) = AgUi::Encoder.new(thread, run, **).encode_all(events)

  def types(frames) = frames.map(&:type)

  def test_the_recorded_run_matches_the_rust_golden_byte_for_byte
    frames = encode_all(recorded_run, 'thread-1', 'run-1')
    golden = JSON.parse(File.read(GOLDEN))
    assert_equal golden, frames.map(&:to_h)
    # Same key order as serde, so the SSE data lines are identical.
    assert_equal JSON.generate(golden), JSON.generate(frames.map(&:to_h))
    assert_equal golden, golden.map { |f| AgUi::Frame.from_h(f).to_h }, 'round trip'
  end

  def test_the_recorded_run_is_well_bracketed
    frames = encode_all(recorded_run)
    open_msgs = []
    open_calls = []
    ended = []
    step = nil
    frames.each do |f|
      e = f.event
      case e['type']
      when 'TEXT_MESSAGE_START', 'REASONING_MESSAGE_START' then open_msgs << e['messageId']
      when 'TEXT_MESSAGE_CONTENT', 'REASONING_MESSAGE_CONTENT'
        assert_includes open_msgs, e['messageId']
        refute_empty e['delta']
      when 'TEXT_MESSAGE_END', 'REASONING_MESSAGE_END' then assert open_msgs.delete(e['messageId'])
      when 'TOOL_CALL_START' then open_calls << e['toolCallId']
      when 'TOOL_CALL_ARGS' then assert_includes open_calls, e['toolCallId']
      when 'TOOL_CALL_END' then ended << open_calls.delete(e['toolCallId'])
      when 'TOOL_CALL_RESULT' then assert_includes ended, e['toolCallId']
      when 'STEP_STARTED'
        assert_nil step
        step = e['stepName']
      when 'STEP_FINISHED'
        assert_equal step, e['stepName']
        step = nil
      end
    end
    assert_empty open_msgs
    assert_empty open_calls
    assert_nil step
    args = frames.select { |f| f.type == 'TOOL_CALL_ARGS' && f.event['toolCallId'] == 'call_1' }
    assert_equal '{"file_path":"a.md","content":"hi"}', args.map { |f| f.event['delta'] }.join,
                 'streamed arguments are not sent twice'
    last = frames.last.event
    assert_equal({ 'type' => 'success' }, last['outcome'])
    assert_equal 30, last['usage'][0]['inputTokens']
    assert last['result'].key?('verdict')
  end

  def test_seq_rises_by_one_and_resume_replays_the_rest
    frames = encode_all(recorded_run)
    assert_equal (1..frames.size).to_a, frames.map(&:seq)
    [0, 1, 7, frames.size - 1, frames.size].each do |n|
      rest = AgUi.frames_after(frames, n)
      assert_equal frames.size - n, rest.size
      assert_equal n + 1, rest.first.seq unless rest.empty?
    end
    sse = frames[0].to_sse
    assert sse.start_with?("id: 1\ndata: {\"type\":\"RUN_STARTED\""), sse
    assert_includes sse, '"protocolVersion":"1.0"'
    assert sse.end_with?("\n\n")
  end

  # One sample of every event type, as in the Rust test.
  def every_type
    [
      { 'type' => 'turn_started', 'turn' => 1 },
      { 'type' => 'text_delta', 'text' => 't' },
      { 'type' => 'thinking_delta', 'text' => 'r' },
      { 'type' => 'thinking_tokens', 'tokens' => 150 },
      { 'type' => 'tool_call_started', 'call_id' => 'c1', 'name' => 'edit' },
      { 'type' => 'tool_call_args_delta', 'call_id' => 'c1', 'delta' => '{' },
      { 'type' => 'tool_call_ready', 'call_id' => 'c1', 'name' => 'edit', 'input' => {} },
      { 'type' => 'tool_call_target', 'call_id' => 'c1', 'path' => 'src/main.rs' },
      { 'type' => 'tool_in_flight', 'call_id' => 'ws_1', 'name' => 'web_search',
        'origin' => { 'type' => 'backend', 'id' => 'codex' } },
      { 'type' => 'approval_requested', 'request' => { 'call_id' => 'c1', 'tool' => 'edit', 'input' => {} } },
      { 'type' => 'approval_resolved', 'call_id' => 'c1', 'decision' => { 'type' => 'allow' } },
      { 'type' => 'input_requested', 'request' => { 'id' => 'q1', 'kind' => 'form', 'prompt' => 'Name?' } },
      { 'type' => 'input_resolved', 'request_id' => 'q1', 'response' => { 'values' => 'x', 'responded_by' => 'user' } },
      { 'type' => 'input_failed', 'request_id' => 'q2', 'error' => { 'type' => 'timed_out', 'after_ms' => 30_000 } },
      { 'type' => 'tool_started', 'call_id' => 'c1' },
      { 'type' => 'tool_output_delta', 'call_id' => 'c1', 'chunk' => 'compiling' },
      { 'type' => 'tool_finished', 'call_id' => 'c1',
        'result' => { 'content' => [{ 'type' => 'text', 'text' => 'ok' }] } },
      { 'type' => 'input_delivered', 'text' => 'also docs' },
      { 'type' => 'usage', 'turn' => usage(1), 'total' => usage(1) },
      { 'type' => 'loop_warned', 'detection' => { 'trigger' => 'repeated_failure', 'action' => 'warn', 'count' => 4 } },
      { 'type' => 'loop_halted',
        'detection' => { 'trigger' => 'consecutive_failures', 'action' => 'halt', 'count' => 10 } },
      { 'type' => 'stream_warning', 'warning' => { 'kind' => 'fabricated_role_marker', 'detail' => 'd' } },
      { 'type' => 'marker',
        'marker' => { 'name' => 'cosmos-done', 'attrs' => {}, 'authenticated' => true, 'offset' => 9 } },
      { 'type' => 'deadline_reached', 'hit' => { 'kind' => 'idle', 'limit_ms' => 60_000 } },
      { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'end_turn' } },
      { 'type' => 'error', 'message' => 'rate limited', 'retryable' => true },
      { 'type' => 'retry_decided', 'attempt' => 1,
        'decision' => { 'type' => 'stop', 'reason' => 'user_visible_output_seen' } },
      { 'type' => 'run_verdict', 'verdict' => { 'completion' => { 'type' => 'done' } } },
      { 'type' => 'timeline', 'timeline' => timeline },
      { 'type' => 'raw', 'source' => 'codex', 'value' => { 'type' => 'item.completed' } },
      { 'type' => 'session_reseeded', 'backend' => 'claude', 'reasons' => ['resume_rejected'] }
    ]
  end

  # The variants of the Rust +AgentEvent+ enum, read from its source.
  def rust_types
    src = File.read(RUST_EVENTS)
    body = src[src.index('pub enum AgentEvent {')..]
    body = body[0...body.index("\n}\n")]
    names = body.lines.filter_map { |l| l[/\A {4}([A-Z][A-Za-z0-9]*)/, 1] }
    names.to_set { |name| name.gsub(/(?<!\A)([A-Z])/, '_\1').downcase }
  end

  # The event types the Ruby producers write: the tool loop's +events:+ log
  # and the backend gem's normalizers, approvals and runs.
  def ruby_producer_types
    sources = Dir[File.join(RUBY_ROOT, 'cosmos-llm-ruby-tool/lib/cosmos/llm/tool/loop*.rb')] +
              Dir[File.join(RUBY_ROOT, 'cosmos-llm-ruby-backend/lib/cosmos/llm/backend/**/*.rb')]
    # launch.rb writes a CLI's stdin (+{"type": "user"}+), not events.
    sources.reject { |path| File.basename(path) == 'launch.rb' }.flat_map do |path|
      src = File.read(path)
      src.scan(/(?:emit|push)\('type' => '(\w+)'/).flatten +
        src.scan(/loop_event\('(\w+)'/).flatten +
        src.scan(/\{ 'type' => '(\w+)', '(?:request|call_id|message|retryable)' =>/).flatten
    end.to_set
  end

  def test_every_known_type_has_an_encoding
    known = rust_types
    skip 'Rust sources not in this checkout' if known.empty?
    assert_equal known, AgUi::EVENT_TYPES.to_set, 'NATIVE_TYPES + CUSTOM_TYPES must list every AgentEvent variant'
    produced = ruby_producer_types
    assert_operator produced.size, :>=, 15, "found too few producers: #{produced.to_a}"
    missing = produced - AgUi::EVENT_TYPES.to_set
    assert_empty missing, "Ruby producers emit types with no AG-UI encoding: #{missing.to_a}"
    assert_equal AgUi::EVENT_TYPES.to_set, every_type.to_set { |e| e['type'] }, 'sample every type below'
  end

  def test_every_type_is_encoded_and_none_is_dropped
    enc = AgUi::Encoder.new('t', 'r')
    every_type.each do |e|
      type = e['type']
      frames = enc.encode(e)
      customs = frames.select { |f| f.type == 'CUSTOM' }.map { |f| [f.event['name'], f.event['value']] }
      if AgUi::CUSTOM_TYPES.include?(type)
        assert_equal [["cosmos.#{type}", Cosmos::Llm::Observe.sorted_json(e)]], customs, type
      else
        assert_empty customs, "#{type} fell back to CUSTOM: #{types(frames)}"
        refute_empty types(frames) - ['RUN_STARTED'], "#{type} produced nothing"
      end
    end
    assert_equal 'RUN_ERROR', enc.finish.last.type, 'the error was not recovered'
    assert_empty enc.finish, 'finish is idempotent'
  end

  def test_an_unknown_type_is_sent_whole_as_custom
    frames = AgUi::Encoder.new('t', 'r').encode(type: 'brand_new', detail: 'x')
    assert_equal({ 'type' => 'CUSTOM', 'name' => 'cosmos.brand_new',
                   'value' => { 'detail' => 'x', 'type' => 'brand_new' } }, frames.last.event)
  end

  def test_a_retried_error_is_not_the_run_error
    run = [
      { 'type' => 'turn_started', 'turn' => 1 },
      { 'type' => 'error', 'message' => 'overloaded', 'retryable' => true },
      { 'type' => 'timeline', 'timeline' => timeline },
      { 'type' => 'retry_decided', 'attempt' => 1, 'decision' => { 'type' => 'retry', 'delay_ms' => 10 } },
      { 'type' => 'turn_started', 'turn' => 1 },
      { 'type' => 'text_delta', 'text' => 'ok' },
      { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'end_turn' } }
    ]
    frames = encode_all(run)
    steps = frames.select { |f| f.type == 'STEP_STARTED' }.map { |f| f.event['stepName'] }
    assert_equal ['turn 1', 'attempt 2 turn 1'], steps
    assert_equal 'RUN_FINISHED', frames.last.type

    failed = encode_all([{ 'type' => 'error', 'message' => 'bad key', 'retryable' => false }])
    assert_equal({ 'type' => 'RUN_ERROR', 'message' => 'bad key', 'code' => 'failed' }, failed.last.event)
  end

  def test_an_unanswered_question_ends_the_run_as_an_interrupt
    run = [
      { 'type' => 'turn_started', 'turn' => 1 },
      { 'type' => 'tool_call_started', 'call_id' => 'c1', 'name' => 'ask_user' },
      { 'type' => 'input_requested',
        'request' => { 'id' => 'c1', 'kind' => 'form', 'prompt' => 'Name?', 'schema' => { 'type' => 'string' } } },
      { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'interrupted' } }
    ]
    frames = encode_all(run)
    assert_operator types(frames).index('TOOL_CALL_END'), :<, types(frames).index('STEP_FINISHED')
    outcome = frames.last.event['outcome']
    assert_equal 'interrupt', outcome['type']
    assert_equal [{ 'id' => 'c1', 'reason' => 'input_required', 'message' => 'Name?',
                    'responseSchema' => { 'type' => 'string' } }], outcome['interrupts']

    cancelled = encode_all([{ 'type' => 'turn_started', 'turn' => 1 },
                            { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'interrupted' } }])
    assert_equal({ 'type' => 'cancelled' }, cancelled.last.event['outcome'])
  end

  def test_a_redactor_runs_before_encoding
    run = [
      { 'type' => 'text_delta', 'text' => 'key sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789ABCD' },
      { 'type' => 'tool_call_ready', 'call_id' => 'c1', 'name' => 'mcp__crm__lookup',
        'input' => { 'email' => 'bob@example.com' } }
    ]
    wire = JSON.generate(encode_all(run, redactor: Cosmos::Llm::Observe::AgentEventRedactor.new).map(&:to_h))
    refute_includes wire, 'sk-ant-api03'
    refute_includes wire, 'bob@example.com'
    assert_includes wire, '[REDACTED:tool_input:mcp]'
  end

  def test_symbol_keys_are_accepted
    frames = AgUi::Encoder.new('t', 'r').encode(type: :text_delta, text: 'Hi')
    assert_equal %w[RUN_STARTED TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT], types(frames)
  end

  # A Rack app as the README shows it, driven with a plain env hash: no
  # Rack or Rails needed.
  def app(events, closed)
    lambda do |env|
      body = AgUi::SseBody.new(events, thread_id: 't', run_id: 'r', after: AgUi.last_event_id(env),
                                       on_close: -> { closed << true })
      AgUi.rack_response(body)
    end
  end

  def drive(app, env)
    status, headers, body = app.call(env)
    chunks = body.each.to_a
    body.close
    [status, headers, chunks]
  end

  def test_sse_body_streams_a_run_over_rack_and_resumes
    closed = []
    status, headers, chunks = drive(app(recorded_run, closed), {})
    assert_equal 200, status
    assert_equal 'text/event-stream', headers['content-type']
    assert_equal 'no-cache', headers['cache-control']
    frames = encode_all(recorded_run)
    assert_equal frames.map(&:to_sse), chunks
    assert_equal [true], closed
    assert(chunks.all? { |c| c.is_a?(String) && c.end_with?("\n\n") })

    _, _, resumed = drive(app(recorded_run, closed), { 'HTTP_LAST_EVENT_ID' => '7' })
    assert_equal AgUi.frames_after(frames, 7).map(&:to_sse), resumed
    _, _, by_query = drive(app(recorded_run, closed), { 'QUERY_STRING' => 'last_event_id=40' })
    assert_equal(["id: 41\n"], by_query.map { |c| c.lines.first })
  end

  def test_sse_body_reads_a_live_queue
    queue = Queue.new
    events = Enumerator.new do |y|
      while (e = queue.pop) != :done
        y << e
      end
    end
    body = AgUi::SseBody.new(events, thread_id: 't', run_id: 'r', heartbeat: true)
    chunks = []
    reader = Thread.new { body.each { |c| chunks << c } }
    queue << { 'type' => 'text_delta', 'text' => 'Hi' }
    queue << :done
    reader.join(5)
    assert_equal ": ok\n\n", chunks.first
    assert_equal(%w[RUN_STARTED TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED],
                 chunks.drop(1).map { |c| JSON.parse(c.lines[1].delete_prefix('data: '))['type'] })
  end

  def test_last_event_id_ignores_junk
    assert_equal 0, AgUi.last_event_id({})
    assert_equal 0, AgUi.last_event_id({ 'HTTP_LAST_EVENT_ID' => 'abc' })
    assert_equal 0, AgUi.last_event_id({ 'HTTP_LAST_EVENT_ID' => '-3' })
    assert_equal 12, AgUi.last_event_id({ 'HTTP_LAST_EVENT_ID' => ' 12 ' })
    assert_equal 5, AgUi.last_event_id({ 'QUERY_STRING' => 'after=5' })
  end
end
