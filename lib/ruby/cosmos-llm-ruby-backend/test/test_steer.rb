# frozen_string_literal: true

require_relative 'test_helper'

# Mid-turn steering: the handle, planning, and a fake Claude Code paused on
# a tool. Ports the Rust crate's steer.rs and launch.rs unit tests and the
# steering module of tests/fake_cli.rs.
class TestSteer < Minitest::Test
  include FakeCli

  def reg = @reg ||= B::Registry.builtin

  def test_golden_files_round_trip
    steering = RustCrate.json('tests/golden/steering.json')
    parsed = steering.map { |h| B::Steering.from_h(h) }
    assert_equal steering, parsed.map(&:to_h)
    assert_equal :stdin_jsonl, parsed[1].type
    assert_equal B::STEER_REFUSALS.map(&:to_s), RustCrate.json('tests/golden/steer_refused.json')
  end

  def test_the_handle_follows_the_run
    h = B::SteerHandle.new
    assert_equal :not_started, h.refusal
    assert_equal :not_started, h.inject('zero')
    h.open
    assert_nil h.refusal
    assert_equal :ok, h.inject('one')
    assert_equal ['one'], h.take
    assert_empty h.take
    h.close
    assert_equal :stdin_closed, h.inject('two')
    h.finish
    assert_equal :run_terminal, h.inject('three')
    err = assert_raises(B::SteerRefused) { h.inject!('three') }
    assert_equal :run_terminal, err.reason
    assert_equal 'the run has ended', err.message
    h.unsupported
    h.finish
    assert_equal :runtime_unsupported, h.inject('four')
    # Each run resets it.
    h.open
    assert_equal :ok, h.inject('five')
  end

  def test_a_steered_claude_turn_keeps_its_prompt_on_stdin_as_stream_json
    t = turn('hi', posture: :unattended, steer: true)
    inv = B.plan(reg['claude'], B::Detected.assume('claude', '/bin/claude'), t)
    assert_equal :stdin_jsonl, inv.steering.type
    assert_equal :stdin, inv.prompt_method
    assert(inv.args.each_cons(2).any? { |pair| pair == ['--input-format', 'stream-json'] })
    assert_equal B::Planner.stream_json_user_message('hi'), inv.stdin
    assert_equal({ 'type' => 'stdin_jsonl' }, inv.to_h['steering'])
    assert_equal true, t.to_h['steer']

    # Codex has no channel: the flag changes nothing.
    inv = B.plan(reg['codex'], B::Detected.assume('codex', '/bin/codex'), t)
    assert inv.steering.none?
    assert_equal 'hi', inv.stdin
    refute inv.to_h.key?('steering')

    # Without the flag Claude gets its usual text prompt.
    inv = B.plan(reg['claude'], B::Detected.assume('claude', '/bin/claude'), turn('hi', posture: :unattended))
    assert_equal 'hi', inv.stdin
    refute_includes inv.args, '--input-format'
  end

  def test_steering_must_fit_the_spec
    acp = B::BackendSpec.from_h('id' => 'acp', 'bins' => ['acp'], 'args' => [], 'stream_format' => 'acp_json_rpc',
                                'prompt_delivery' => { 'methods' => ['protocol'] }, 'approvals' => 'routed')
    assert_includes acp.with(steering: B::Steering.new(type: :stdin_jsonl)).validate,
                    'steering stdin_jsonl needs prompt_delivery.methods to allow stdin'
    assert_empty acp.with(steering: B::Steering.new(type: :rpc, rpc_method: 'session/steer')).validate
    assert_includes reg['claude'].with(steering: B::Steering.new).validate,
                    'a rule uses the steering condition but steering is none'
  end

  # A fake Claude Code in --input-format stream-json mode: it reads the
  # prompt line, pauses on a tool call reading the next line, finishes the
  # turn, then waits for stdin to close before exiting.
  def fake_claude
    d = @dir
    write_script('claude', <<~SH)
      echo "$*" > #{d}/args
      read -r first; echo "$first" > #{d}/first
      echo '{"type":"system","subtype":"init","session_id":"st-1"}'
      echo '{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"make"}}],"stop_reason":"tool_use"}}'
      read -r injected; echo "$injected" > #{d}/injected
      echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"built","is_error":false}]}}'
      echo '{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":"steered"}],"stop_reason":"end_turn"}}'
      echo '{"type":"result","subtype":"success","is_error":false,"num_turns":2,"duration_api_ms":9,"usage":{"input_tokens":4,"output_tokens":2}}'
      cat > /dev/null
      echo closed > #{d}/closed
    SH
  end

  def read(name) = File.read(File.join(@dir, name))

  def test_a_message_injected_during_a_tool_pause_reaches_the_cli
    bin = fake_claude
    handle = B::SteerHandle.new
    assert_equal :not_started, handle.refusal
    events = []
    outcome = nil
    runner = Thread.new do
      outcome = B.run(reg['claude'], B::Detected.assume('claude', bin), turn('build it', posture: :unattended),
                      steer: handle) do |e|
        assert_equal :ok, handle.inject('also check the README') if e['type'] == 'tool_call_ready'
        events << e
      end
    end
    assert runner.join(10), 'stdin is closed after the result, so the CLI exits'

    assert outcome.completed? && !outcome.failed?, events.inspect
    assert_includes read('args'), '--input-format stream-json'
    assert_equal B::Planner.stream_json_user_message('build it'), read('first')
    assert_equal B::Planner.stream_json_user_message('also check the README'), read('injected')
    assert_equal "closed\n", read('closed')
    assert_includes events, { 'type' => 'input_delivered', 'text' => 'also check the README' }
    assert_includes events, { 'type' => 'text_delta', 'text' => 'steered' }
    # The tool pause is not the end of the turn: the message was delivered
    # before the tool's result, while stdin was still open.
    delivered = events.index { |e| e['type'] == 'input_delivered' }
    finished = events.index { |e| e['type'] == 'tool_finished' }
    assert_operator delivered, :<, finished
    assert_equal :run_terminal, handle.inject('late')
  end

  def test_a_backend_without_a_channel_is_runtime_unsupported
    bin = write_script('codex', <<~SH)
      cat > /dev/null
      echo '{"type":"thread.started","thread_id":"t"}'
      echo '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
    SH
    handle = B::SteerHandle.new
    during = nil
    outcome = B.run(reg['codex'], B::Detected.assume('codex', bin), turn('go', posture: :unattended),
                    steer: handle) { during ||= handle.inject('x') }
    assert outcome.completed?
    assert_equal :runtime_unsupported, during
    assert_equal :runtime_unsupported, handle.inject('x')
  end
end
