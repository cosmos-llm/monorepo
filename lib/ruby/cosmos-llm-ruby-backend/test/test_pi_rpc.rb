# frozen_string_literal: true

require_relative 'test_helper'
require 'rbconfig'

# The pi RPC driver end to end against a scripted fake pi
# (test/fake_pi.rb), and its normalizer on recorded lines. Ports the Rust
# crate's tests/pi_rpc_fake.rs and the pi_rpc.rs and normalize/pi.rs tests.
class TestPiRpc < Minitest::Test
  include FakeCli

  P = Cosmos::Llm::Backend::PiRpc
  PI = File.expand_path('fake_pi.rb', __dir__)

  # What one run produced.
  Ran = Struct.new(:outcome, :events) do
    def text = events.select { |e| e['type'] == 'text_delta' }.map { |e| e['text'] }.join

    def stops = events.select { |e| e['type'] == 'turn_finished' }.map { |e| e.dig('stop', 'type') }
  end

  def pi_bin = @pi_bin ||= write_script('fake-pi', %(exec "#{RbConfig.ruby}" "#{PI}" "$@"))

  def pi_spec(scenario)
    spec('id' => 'fake-pi', 'bins' => ['fake-pi'], 'args' => [{ 'args' => ['--mode', 'rpc'] }],
         'prompt_delivery' => { 'methods' => ['protocol'] }, 'stream_format' => 'pi_rpc', 'approvals' => 'none',
         'resume' => { 'mode' => 'capture' }, 'steering' => { 'type' => 'rpc', 'method' => 'steer' },
         'env' => { 'FAKE_PI_SCENARIO' => scenario })
  end

  def pi_turn(**) = turn('do it', posture: :unattended, **)

  def go(scenario, turn = pi_turn, on_text: nil, **)
    events = []
    outcome = B.run(pi_spec(scenario), B::Detected.assume('fake-pi', pi_bin), turn, **) do |e|
      on_text&.call(e['text']) if e['type'] == 'text_delta'
      events << e
    end
    Ran.new(outcome, events)
  end

  def quick = B::DriverSettings.new(exit_grace_ms: 300, term_grace_ms: 300)

  def test_dialogs_become_input_requests
    req = P.ui_request('type' => 'extension_ui_request', 'id' => 'u1', 'method' => 'select', 'title' => 'Allow?',
                       'options' => %w[Allow Block])
    assert_equal 'Allow', req.default
    assert_equal :choice, req.kind
    confirm = P.ui_request('id' => 'c', 'method' => 'confirm', 'title' => 'Sure?', 'message' => 'Really.',
                           'timeout' => 50)
    assert_equal ["Sure?\n\nReally.", true, 50, :default],
                 [confirm.prompt, confirm.default, confirm.timeout_ms, confirm.on_timeout]
    assert_nil P.ui_request('type' => 'extension_ui_request', 'id' => 'u2', 'method' => 'notify')
    assert_equal({ 'type' => 'extension_ui_response', 'id' => 'u', 'confirmed' => true },
                 P.ui_response('u', 'confirm', true))
    assert_equal({ 'type' => 'extension_ui_response', 'id' => 'u', 'value' => 'Allow' },
                 P.ui_response('u', 'select', 'Allow'))
    assert_equal({ 'type' => 'extension_ui_response', 'id' => 'u', 'cancelled' => true },
                 P.ui_response('u', 'input', nil))
  end

  def test_a_slow_answer_times_out_to_the_default
    req = P.ui_request('id' => 'c', 'method' => 'confirm', 'title' => 'Sure?', 'timeout' => 50)
    settled = P.settle(lambda { |_|
      sleep 1
      Cosmos::Llm::UserAnswer.answered(false)
    }, req)
    assert_equal Cosmos::Llm::HumanInputResponse.new(values: true, responded_by: :timeout), settled
  end

  def test_an_accepted_prompt_runs_until_agent_end
    File.binwrite(File.join(@dir, 'shot.png'), 'foo')
    ran = go('turn', pi_turn(images: ['shot.png']))
    # The events after success: true arrived, so the reply did not end it.
    assert_equal 'prompt=do it images=1 data=Zm9v;done', ran.text
    assert ran.outcome.completed?
    refute ran.outcome.failed?
    assert_equal '/s/new.jsonl', ran.outcome.session_id
    assert_equal %w[tool_use end_turn], ran.stops
    finished = ran.events.find { |e| e['type'] == 'tool_finished' && e['call_id'] == 'c1' }
    assert_equal 'fn main() {}', finished.dig('result', 'content', 0, 'text')
    assert_equal 24, ran.events.reverse.find { |e| e['type'] == 'usage' }.dig('total', 'total_tokens')
    # pi exits when stdin closes; no signal was needed.
    assert_equal 0, ran.outcome.exit.code
  end

  def test_a_rejected_prompt_fails_the_run
    ran = go('reject')
    assert ran.outcome.failed?
    refute ran.outcome.completed?
    assert(ran.events.any? { |e| e['type'] == 'error' && e['message'].include?('prompt rejected: model not found') })
  end

  def test_dialogs_get_their_defaults_without_an_input
    ran = go('ui')
    assert_includes ran.text, '"confirmed":true'
    assert_includes ran.text, '"value":"red"'
    assert_includes ran.text, 'input={"type":"extension_ui_response","id":"u3","cancelled":true'
    # Three questions, each requested and resolved or failed; notify is not one.
    assert_equal(3, ran.events.count { |e| e['type'] == 'input_requested' })
    assert_equal(2, ran.events.count { |e| e['type'] == 'input_resolved' })
    assert_equal({ 'type' => 'input_failed', 'request_id' => 'u3', 'error' => { 'type' => 'unavailable' } },
                 ran.events.find { |e| e['type'] == 'input_failed' })
  end

  def test_dialogs_go_through_the_input
    input = lambda do |req|
      case req.kind
      when :confirmation then Cosmos::Llm::UserAnswer.answered(false)
      when :choice then Cosmos::Llm::UserAnswer.answered('blue')
      else Cosmos::Llm::UserAnswer.answered('Ada')
      end
    end
    ran = go('ui', input: input)
    assert_includes ran.text, '"confirmed":false'
    assert_includes ran.text, '"value":"blue"'
    assert_includes ran.text, '"value":"Ada"'
    assert_equal(3, ran.events.count { |e| e['type'] == 'input_resolved' })
  end

  def test_cancelling_clears_the_queue_and_aborts
    token = Cosmos::Llm::CancelToken.new
    ran = go('cancel', cancel: token, on_text: ->(_) { token.cancel })
    assert ran.outcome.interrupted?
    assert_equal 'interrupted', ran.stops.last
  end

  def test_a_stored_session_is_switched_to
    ran = go('resume', pi_turn(resume_session_id: '/s/old.jsonl'))
    assert_equal true, ran.outcome.resumed
    assert_equal '/s/old.jsonl', ran.outcome.session_id
  end

  def test_a_refused_switch_keeps_the_new_session
    ran = go('resume-fail', pi_turn(resume_session_id: '/s/old.jsonl'))
    assert_equal false, ran.outcome.resumed
    assert_equal '/s/new.jsonl', ran.outcome.session_id
    assert ran.outcome.completed?
  end

  def test_a_steered_message_is_sent_as_steer
    handle = B::SteerHandle.new
    ran = go('steer', steer: handle, on_text: ->(t) { handle.inject('use tabs') if t == 'waiting' })
    assert ran.text.end_with?(' steered=use tabs'), ran.text
    assert_includes ran.events, { 'type' => 'input_delivered', 'text' => 'use tabs' }
  end

  def test_a_retried_error_is_not_a_failure
    ran = go('retry')
    assert ran.outcome.completed?, ran.events.inspect
    refute ran.outcome.failed?
    assert_includes ran.text, 'recovered'
  end

  def test_a_lingering_pi_gets_sigterm
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ran = go('linger', driver: quick)
    assert ran.outcome.completed?
    refute ran.outcome.failed?
    assert_equal 15, ran.outcome.exit.signal
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
  end

  def test_a_pi_that_ignores_sigterm_is_killed
    ran = go('stubborn', driver: quick)
    assert ran.outcome.completed?
    assert_equal 9, ran.outcome.exit.signal
  end

  # -- the normalizer on recorded lines

  def feed(lines)
    s = B::Normalize.for_format(:pi_rpc, backend: 'pi')
    events = lines.flat_map { |l| s.feed(B::Frame.json(l)) }
    ended = s.ended?
    [events + s.finish, ended]
  end

  def test_a_tool_turn_then_a_text_turn
    call = { 'type' => 'toolCall', 'id' => 'c1', 'name' => 'bash', 'arguments' => { 'command' => 'ls' } }
    usage = { 'input' => 10, 'output' => 5, 'cacheRead' => 2, 'cacheWrite' => 0, 'totalTokens' => 15,
              'cost' => { 'total' => 0.01 } }
    update = ->(e) { { 'type' => 'message_update', 'assistantMessageEvent' => e } }
    lines = [
      { 'type' => 'agent_start' }, { 'type' => 'turn_start' },
      update.call('type' => 'toolcall_start', 'contentIndex' => 0, 'id' => 'c1', 'toolName' => 'bash'),
      update.call('type' => 'toolcall_delta', 'contentIndex' => 0, 'delta' => '{"command":"ls"}'),
      update.call('type' => 'toolcall_end', 'contentIndex' => 0, 'toolCall' => call),
      { 'type' => 'tool_execution_start', 'toolCallId' => 'c1', 'toolName' => 'bash',
        'args' => { 'command' => 'ls' } },
      { 'type' => 'tool_execution_end', 'toolCallId' => 'c1', 'toolName' => 'bash',
        'result' => { 'content' => [{ 'type' => 'text', 'text' => 'a.rs' }] }, 'isError' => false },
      { 'type' => 'turn_end', 'message' => { 'role' => 'assistant', 'usage' => usage,
                                             'stopReason' => 'toolUse' } },
      { 'type' => 'turn_start' },
      update.call('type' => 'text_delta', 'contentIndex' => 0, 'delta' => 'Found a.rs'),
      { 'type' => 'turn_end', 'message' => { 'role' => 'assistant', 'usage' => usage,
                                             'stopReason' => 'stop' } },
      { 'type' => 'agent_end', 'messages' => [] }
    ]
    events, ended = feed(lines)
    assert ended
    stops = events.select { |e| e['type'] == 'turn_finished' }.map { |e| e.dig('stop', 'type') }
    assert_equal %w[tool_use end_turn], stops
    assert(events.any? { |e| e['type'] == 'tool_call_ready' && e['name'] == 'bash' })
    assert_includes events, { 'type' => 'tool_started', 'call_id' => 'c1' }
    last = events.reverse.find { |e| e['type'] == 'usage' }
    assert_equal 30, last.dig('total', 'total_tokens')
    assert_in_delta 0.02, last.dig('total', 'cost')
  end

  def test_a_retrying_agent_end_is_not_the_end
    _, ended = feed([{ 'type' => 'turn_start' },
                     { 'type' => 'turn_end', 'message' => { 'role' => 'assistant', 'stopReason' => 'error',
                                                            'errorMessage' => '529 overloaded' } },
                     { 'type' => 'agent_end', 'willRetry' => true }])
    refute ended
  end
end
