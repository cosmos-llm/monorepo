# frozen_string_literal: true

require_relative 'test_helper'
require 'rbconfig'

# The ACP client end to end against a scripted fake agent
# (test/fake_acp_agent.rb). Ports the Rust crate's tests/acp_fake.rs.
class TestAcp < Minitest::Test
  include FakeCli

  A = Cosmos::Llm::Backend::Acp
  D = Cosmos::Llm::Decision
  AGENT = File.expand_path('fake_acp_agent.rb', __dir__)

  # What one run produced.
  Ran = Struct.new(:outcome, :events) do
    def text = events.select { |e| e['type'] == 'text_delta' }.map { |e| e['text'] }.join

    def finished(call)
      events.find { |e| e['type'] == 'tool_finished' && e['call_id'] == call }&.fetch('result') or
        raise "no tool_finished for #{call}: #{events}"
    end

    def last_stop = events.reverse.find { |e| e['type'] == 'turn_finished' }&.dig('stop', 'type')

    def error = events.find { |e| e['type'] == 'error' }

    # The event kinds for one call, in order.
    def call_events(call)
      names = { 'tool_call_started' => 'started', 'tool_call_ready' => 'ready', 'tool_in_flight' => 'in_flight',
                'tool_started' => 'running', 'tool_finished' => 'finished',
                'approval_requested' => 'approval_requested', 'approval_resolved' => 'approval_resolved' }
      events.filter_map do |e|
        id = e['type'] == 'approval_requested' ? e.dig('request', 'call_id') : e['call_id']
        names[e['type']] if id == call
      end
    end
  end

  def agent_bin = @agent_bin ||= write_script('fake-acp', %(exec "#{RbConfig.ruby}" "#{AGENT}" "$@"))

  def acp_spec(scenario, **extra)
    spec({ 'id' => 'fake-acp', 'bins' => ['fake-acp'], 'args' => [{ 'args' => ['--acp'] }],
           'prompt_delivery' => { 'methods' => ['protocol'] }, 'stream_format' => 'acp_json_rpc',
           'approvals' => 'routed', 'env' => { 'FAKE_ACP_SCENARIO' => scenario } }.merge(extra))
  end

  def go(scenario, turn = turn('do it'), **)
    events = []
    outcome = B.run(acp_spec(scenario), B::Detected.assume('fake-acp', agent_bin), turn, events: events, **)
    Ran.new(outcome, events)
  end

  # An approver that checks the request and counts the calls.
  def counting(decision)
    asked = []
    approver = lambda do |req|
      assert_equal({ 'type' => 'backend', 'id' => 'fake-acp', 'tool' => 'execute' }, req.origin)
      assert_equal 'bash', req.tool
      assert_equal({ 'command' => 'ls' }, req.input)
      asked << req
      decision
    end
    [asked, approver]
  end

  def selected(id) = A::PermissionOutcome.selected(id)

  def test_golden_files_round_trip
    s = RustCrate.json('tests/golden/acp_settings.json')
    assert_equal s, A::AcpSettings.from_h(s).to_h
    assert_equal A::AcpSettings.new, A::AcpSettings.from_h(s)
    r = RustCrate.json('tests/golden/permission_record.json')
    rec = A::PermissionRecord.from_h(r)
    assert_equal r, rec.to_h
    assert_equal :selected, rec.outcome.type
    inv = RustCrate.json('tests/golden/invocation_acp.json')
    parsed = B::Invocation.from_h(inv)
    assert_equal inv, parsed.to_h
    assert_equal :protocol, parsed.prompt_method
  end

  def test_decisions_map_onto_offered_options
    opts = [A::PermissionOption.new(option_id: 'always', name: 'Always', kind: :allow_always),
            A::PermissionOption.new(option_id: 'once', name: 'Once', kind: :allow_once),
            A::PermissionOption.new(option_id: 'reject', name: 'Reject', kind: :reject_once)]
    always = D.allow_always(Cosmos::Llm::ApprovalScope.tool('bash'))
    assert_equal 'once', A.choose_option(D.allow, opts).option_id
    assert_equal 'always', A.choose_option(always, opts).option_id
    assert_equal 'reject', A.choose_option(D.deny('x'), opts).option_id
    assert A.choose_option(D.abort, opts).cancelled?

    session = opts + [A::PermissionOption.new(option_id: A::SESSION_OPTION_ID, kind: :whatever)]
    assert_equal :other, session.last.kind
    assert_equal A::SESSION_OPTION_ID, A.choose_option(always, session).option_id
    only_always = [A::PermissionOption.new(option_id: 'a', kind: :allow_always)]
    assert_nil A.choose_option(D.allow, only_always)
    assert_nil A.choose_option(D.deny('x'), only_always)
    assert_equal({ 'outcome' => { 'outcome' => 'selected', 'optionId' => 'x' } }, selected('x').to_wire)
  end

  def test_a_recorded_acp_stream_normalizes_in_loop_order
    frames = [
      { 'jsonrpc' => '2.0', 'id' => 1, 'result' => { 'sessionId' => 's1' } },
      note('sessionUpdate' => 'agent_thought_chunk', 'content' => { 'type' => 'text', 'text' => 'hmm' }),
      note('sessionUpdate' => 'tool_call', 'toolCallId' => 't1', 'title' => 'List', 'kind' => 'execute',
           'status' => 'pending', 'rawInput' => { 'command' => 'ls' }),
      note('sessionUpdate' => 'tool_call_update', 'toolCallId' => 't1', 'status' => 'in_progress'),
      note('sessionUpdate' => 'tool_call_update', 'toolCallId' => 't1', 'status' => 'completed',
           'content' => [{ 'type' => 'content', 'content' => { 'type' => 'text', 'text' => 'a.txt' } }]),
      note('sessionUpdate' => 'agent_message_chunk', 'content' => { 'type' => 'text', 'text' => 'Done' }),
      { 'jsonrpc' => '2.0', 'id' => 2,
        'result' => { 'stopReason' => 'end_turn',
                      'usage' => { 'inputTokens' => 10, 'outputTokens' => 4, 'totalTokens' => 14 } } }
    ]
    stdout = frames.map { |f| "#{JSON.generate(f)}\n" }.join
    events = B::Normalize.normalize_all(:acp_json_rpc, stdout, backend: 'fake')
    assert_equal(%w[turn_started thinking_delta tool_call_started tool_call_ready tool_started tool_finished
                    text_delta usage turn_finished], events.map { |e| e['type'] })
    assert_equal 'bash', events[2]['name']
    assert_equal({ 'type' => 'backend', 'id' => 'fake', 'tool' => 'execute' }, events[2]['origin'])
    assert_equal [{ 'type' => 'text', 'text' => 'a.txt' }], events[5]['result']['content']
    refute events[5]['result']['is_error']
    assert_equal 14, events[7]['turn']['total_tokens']
  end

  def test_a_permission_request_becomes_an_approval_request
    s = B::Normalize.for_format(:acp_json_rpc, backend: 'fake')
    s.begin_prompt
    req = s.permission('toolCallId' => 't9', 'title' => 'Edit main.rs', 'kind' => 'edit',
                       'rawInput' => { 'path' => '/src/main.rs' },
                       'locations' => [{ 'path' => '/src/main.rs', 'line' => 3 }])
    assert_equal 't9', req.call_id
    assert_equal 'edit', req.tool
    assert req.hints.destructive
    assert_equal ['/src/main.rs'], req.hints.paths
    assert_equal 'Edit main.rs', req.preview['title']
    assert_equal({ 'type' => 'backend', 'id' => 'fake', 'tool' => 'edit' }, req.origin)
    assert_equal(%w[turn_started tool_call_started tool_call_ready], s.take.map { |e| e['type'] })
  end

  def test_an_unclosed_call_without_input_is_closed_by_the_host
    s = B::Normalize.for_format(:acp_json_rpc, backend: 'fake')
    s.begin_prompt
    s.update('sessionUpdate' => 'tool_call', 'toolCallId' => 't1', 'kind' => 'read', 'status' => 'in_progress')
    s.prompt_finished('stopReason' => 'end_turn')
    events = s.take
    assert_equal(%w[turn_started tool_call_started tool_in_flight tool_call_ready tool_finished turn_finished],
                 events.map { |e| e['type'] })
    assert_equal({}, events[3]['input'])
    assert events[4]['result']['is_error']
    assert_equal({ 'host_synthesized' => true, 'reason' => 'unreported' }, events[4]['result']['display'])
    assert_equal 'end_turn', events.last['stop']['type']
  end

  def test_interrupting_closes_rows_as_interrupted
    s = B::Normalize.for_format(:acp_json_rpc, backend: 'fake')
    s.begin_prompt
    s.update('sessionUpdate' => 'tool_call', 'toolCallId' => 't1', 'kind' => 'execute', 'status' => 'in_progress',
             'rawInput' => {})
    events = s.interrupt
    assert_equal [{ 'type' => 'text', 'text' => 'Interrupted by user' }], events[-2]['result']['content']
    assert_equal({ 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'interrupted' } }, events.last)
  end

  def test_a_session_is_loaded_and_the_model_and_image_are_sent
    ran = go('echo', turn('do it', model: 'fast-1', images: ['shot.png'], resume_session_id: 'old-9'))
    assert_equal "prompt=do it model=fast-1 session=old-9 image=file://#{File.join(@dir, 'shot.png')}", ran.text
    # The history session/load replays is not this turn's output.
    refute_includes ran.text, 'OLD HISTORY'
    assert ran.outcome.completed? && !ran.outcome.failed?
    assert_equal true, ran.outcome.resumed
    assert_equal 'old-9', ran.outcome.session_id
    assert_equal({ 'type' => 'turn_started', 'turn' => 1 }, ran.events[0])
    assert(ran.events.any? { |e| e['type'] == 'usage' && e['turn']['total_tokens'] == 7 })
    assert_equal 'end_turn', ran.last_stop
  end

  def test_an_agent_that_cannot_load_gets_a_new_session
    ran = go('noload', turn('do it', resume_session_id: 'old-9'))
    assert_equal false, ran.outcome.resumed
    assert_equal 'new-1', ran.outcome.session_id
    assert_includes ran.text, 'session=new-1'
  end

  def resumable(scenario)
    s = acp_spec(scenario).with(resume: B::ResumeSpec.new(mode: :capture))
    conversation = B::Conversation.new(transcript: [Cosmos::Llm::Message.user('rename the crate'),
                                                    Cosmos::Llm::Message.assistant('Renamed in Cargo.toml.')],
                                       last_message_id: 2)
    record = B::ResumeRecord.new(backend: 'fake-acp', session_id: 'old-9', cwd: @dir, last_message_id: 2)
    events = []
    run = B.run_resumable(s, B::Detected.assume('fake-acp', agent_bin), turn('do it'), conversation, record,
                          events: events)
    [run, Ran.new(run.outcome, events)]
  end

  def test_a_session_that_cannot_be_loaded_gets_the_transcript
    %w[noload loadfail].each do |scenario|
      run, ran = resumable(scenario)
      assert run.report.verdict.resume?, scenario
      assert_equal B::RejectionSignal.structured, run.report.rejection
      assert run.report.auto_reseeded && run.report.transcript_sent
      # One process: the client sent the fallback prompt itself.
      assert_equal 1, run.report.runs
      assert_equal false, ran.outcome.resumed
      assert ran.outcome.completed? && !ran.outcome.failed?
      assert_includes ran.text, 'session=new-1'
      assert_includes ran.text, '<transcript>'
      assert_includes ran.text, 'rename the crate'
      refute_includes ran.text, 'OLD HISTORY'
      assert_equal({ 'type' => 'session_reseeded', 'backend' => 'fake-acp', 'reasons' => ['resume_rejected'] },
                   ran.events[0])
      assert_equal 'new-1', run.record.session_id
    end
  end

  def test_a_loaded_session_gets_only_the_new_message
    run, ran = resumable('echo')
    assert run.report.attempted && !run.report.auto_reseeded
    assert_nil run.report.rejection
    assert ran.text.start_with?('prompt=do it model=default session=old-9'), ran.text
  end

  def test_a_steering_request_reaches_the_agent_mid_prompt
    s = acp_spec('steer').with(steering: B::Steering.new(type: :rpc, rpc_method: 'session/steer'))
    assert_empty s.validate
    handle = B::SteerHandle.new
    events = []
    outcome = B.run(s, B::Detected.assume('fake-acp', agent_bin), turn('do it'), steer: handle) do |e|
      assert_equal :ok, handle.inject('use tabs') if e == { 'type' => 'text_delta', 'text' => 'waiting' }
      events << e
    end
    ran = Ran.new(outcome, events)
    assert ran.outcome.completed? && !ran.outcome.failed?
    assert_equal 'waiting steered: use tabs', ran.text
    assert_includes ran.events, { 'type' => 'input_delivered', 'text' => 'use tabs' }
    assert_equal :run_terminal, handle.inject('late')

    # Without a steering method the agent takes nothing mid-turn.
    handle = B::SteerHandle.new
    go('echo', steer: handle)
    assert_equal :runtime_unsupported, handle.inject('x')
  end

  def test_the_model_falls_back_to_set_model
    ran = go('set_model', turn('do it', model: 'm2'))
    assert_includes ran.text, 'model=m2'
    assert ran.outcome.completed?
  end

  def test_a_permission_request_reaches_the_approver
    asked, approver = counting(D.allow)
    ran = go('permission', approver: approver)
    assert_equal 1, asked.size
    assert_equal 'chose once', ran.text
    assert_equal %w[started ready approval_requested approval_resolved running finished], ran.call_events('t1')
    assert_equal 'a.txt', ran.finished('t1')['content'][0]['text']
    rec = ran.outcome.approvals[0]
    assert rec.asked?
    assert_equal selected('once'), rec.outcome
    assert_equal 3, rec.options.size
    request = ran.events.find { |e| e['type'] == 'approval_requested' }['request']
    assert_equal({ 'type' => 'backend', 'id' => 'fake-acp', 'tool' => 'execute' }, request['origin'])
  end

  def test_a_denial_is_sent_as_the_reject_option
    _, approver = counting(D.deny('not today'))
    ran = go('permission', approver: approver)
    assert_equal 'chose reject', ran.text
    assert_equal selected('reject'), ran.outcome.approvals[0].outcome
    # A denied call never runs.
    assert_equal %w[started ready approval_requested approval_resolved finished], ran.call_events('t1')
    result = ran.finished('t1')
    assert result['is_error']
    assert_equal 'User denied: not today', result['content'][0]['text']
  end

  def test_an_abort_cancels_the_turn
    _, approver = counting(D.abort)
    ran = go('permission', approver: approver)
    assert ran.outcome.approvals[0].outcome.cancelled?
    assert_equal 'aborted', ran.last_stop
    assert ran.finished('t1')['is_error']
    refute ran.outcome.interrupted?
  end

  def test_unattended_allows_for_the_session_and_remembers_it
    ran = go('permission_twice', turn('do it', posture: :unattended))
    assert_equal 'chose always,once', ran.text
    first, second = ran.outcome.approvals
    assert first.asked?
    assert_equal D.allow_always(Cosmos::Llm::ApprovalScope.tool('bash')), first.decision
    # The grant answered the second call; nobody was asked.
    refute second.asked?
    assert_equal D.allow, second.decision
    assert_equal %w[started ready running finished], ran.call_events('t2')
  end

  def test_supervised_without_an_approver_denies
    ran = go('permission')
    assert_equal 'chose reject', ran.text
    assert_equal :deny, ran.outcome.approvals[0].decision.type
  end

  def test_no_fitting_option_fails_the_run_instead_of_hanging
    ran = go('noopt', approver: ->(_) { D.allow })
    assert ran.outcome.failed?
    refute ran.outcome.completed?
    assert_includes ran.error['message'], 'no permission option'
    assert ran.outcome.approvals[0].failure
    assert ran.outcome.approvals[0].outcome.cancelled?
    # The row that was shown is closed.
    assert ran.finished('t1')['is_error']
  end

  def test_an_unclosed_tool_call_is_closed_at_turn_end
    ran = go('unclosed')
    assert_equal %w[started ready running finished], ran.call_events('t1')
    result = ran.finished('t1')
    assert result['is_error']
    assert_equal true, result['display']['host_synthesized']
    assert_equal 'end_turn', ran.last_stop
    # The synthesized close comes before the turn ends.
    closed = ran.events.index { |e| e['type'] == 'tool_finished' }
    ended = ran.events.index { |e| e['type'] == 'turn_finished' }
    assert_operator closed, :<, ended
  end

  def test_the_watchdog_fires_after_silence
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ran = go('silent', acp: A::AcpSettings.new(silence_limit_ms: 500))
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.5
    assert ran.outcome.failed?
    assert_includes ran.error['message'], 'idle timeout'
    assert ran.error['retryable']
  end

  def test_each_line_resets_the_watchdog
    # 1.2 s of work, a line every 300 ms, a 700 ms limit.
    ran = go('slow', acp: A::AcpSettings.new(silence_limit_ms: 700))
    assert ran.outcome.completed?, ran.events.inspect
    assert_equal '....', ran.text
  end

  def test_the_watchdog_can_be_disabled
    assert go('slow', acp: A::AcpSettings.new(silence_limit_ms: 0)).outcome.completed?
  end

  def test_cancelling_sends_session_cancel
    token = Cosmos::Llm::CancelToken.new
    Thread.new do
      sleep 0.3
      token.cancel
    end
    ran = go('cancel', cancel: token)
    assert ran.outcome.interrupted?
    assert_equal 'interrupted', ran.last_stop
    # The agent answered the cancel; it was not killed.
    assert_equal 0, ran.outcome.exit.code
  end

  def test_client_methods_we_do_not_offer_are_refused
    assert_equal 'fs error -32601', go('fs').text
  end

  def test_an_overloaded_agent_error_is_retryable
    ran = go('overloaded')
    assert ran.outcome.failed?
    assert_includes ran.error['message'], 'Overloaded'
    assert ran.error['retryable']
  end

  def test_a_crash_reports_stderr
    ran = go('crash')
    assert ran.outcome.failed?
    assert_includes ran.error['message'], 'out of cheese'
    refute ran.error['retryable']
    assert_equal 3, ran.outcome.exit.code
  end

  private

  def note(update)
    { 'jsonrpc' => '2.0', 'method' => 'session/update', 'params' => { 'sessionId' => 's1', 'update' => update } }
  end
end
