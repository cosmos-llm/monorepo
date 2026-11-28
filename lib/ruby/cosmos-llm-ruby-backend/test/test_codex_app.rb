# frozen_string_literal: true

require_relative 'test_helper'
require 'rbconfig'

# The Codex app-server driver end to end against a scripted fake server
# (test/fake_codex_server.rb), and its normalizer on recorded frames. Ports
# the Rust crate's tests/codex_app_fake.rs and normalize/codex_app.rs tests.
class TestCodexApp < Minitest::Test
  include FakeCli

  C = Cosmos::Llm::Backend::CodexApp
  D = Cosmos::Llm::Decision
  SERVER = File.expand_path('fake_codex_server.rb', __dir__)

  # What one run produced.
  Ran = Struct.new(:outcome, :events) do
    def text = events.select { |e| e['type'] == 'text_delta' }.map { |e| e['text'] }.join

    def last_stop = events.reverse.find { |e| e['type'] == 'turn_finished' }&.dig('stop', 'type')

    def kinds(call)
      names = { 'tool_call_ready' => 'ready', 'approval_requested' => 'approval_requested',
                'approval_resolved' => 'approval_resolved', 'tool_started' => 'running',
                'tool_output_delta' => 'output', 'tool_finished' => 'finished' }
      events.filter_map do |e|
        id = e['type'] == 'approval_requested' ? e.dig('request', 'call_id') : e['call_id']
        names[e['type']] if id == call
      end
    end
  end

  def server_bin = @server_bin ||= write_script('fake-codex', %(exec "#{RbConfig.ruby}" "#{SERVER}" "$@"))

  def codex_spec(scenario)
    spec('id' => 'fake-codex', 'bins' => ['fake-codex'], 'args' => [{ 'args' => ['app-server'] }],
         'prompt_delivery' => { 'methods' => ['protocol'] }, 'stream_format' => 'codex_app_server',
         'approvals' => 'routed', 'resume' => { 'mode' => 'capture' },
         'env' => { 'FAKE_CODEX_SCENARIO' => scenario })
  end

  def go(scenario, turn = turn('do it'), cancel_on_text: nil, **)
    events = []
    outcome = B.run(codex_spec(scenario), B::Detected.assume('fake-codex', server_bin), turn, cancel: cancel_on_text,
                                                                                              **) do |e|
      cancel_on_text&.cancel if e['type'] == 'text_delta'
      events << e
    end
    Ran.new(outcome, events)
  end

  def approving(decision)
    lambda do |req|
      assert_equal({ 'type' => 'backend', 'id' => 'fake-codex', 'tool' => 'command_execution' }, req.origin)
      assert_equal 'bash', req.tool
      assert_equal({ 'command' => 'ls', 'cwd' => '/repo' }, req.input)
      assert_equal({ 'reason' => 'list files' }, req.preview)
      decision
    end
  end

  def test_helpers
    assert_equal [0, 153, 4], C.server_version('codex_cli_rs/0.153.4 (Linux 6.6) vscode/1.0')
    assert_equal [1, 2, 3], C.server_version('codex/1.2.3-beta+x')
    assert_nil C.server_version('unknown')
    assert_equal 'accept', C.decision_wire(D.allow)
    assert_equal 'acceptForSession', C.decision_wire(D.allow_always(Cosmos::Llm::ApprovalScope.tool('bash')))
    assert_equal 'decline', C.decision_wire(D.deny('no'))
    assert_equal 'cancel', C.decision_wire(D.abort)
    s = B::DriverSettings.new
    assert_equal s, B::DriverSettings.from_h(s.to_h)
    assert_equal({ 'silence_limit_ms' => 600_000, 'request_timeout_ms' => 120_000, 'cancel_grace_ms' => 5000,
                   'exit_grace_ms' => 5000, 'term_grace_ms' => 2000, 'unarchive_timeout_ms' => 1500 }, s.to_h)
  end

  def test_the_builtin_spec_is_a_routed_protocol_backend
    s = B::Registry.builtin['codex-app-server']
    assert_equal :codex_app_server, s.stream_format
    assert_equal :routed, s.approvals
    assert s.protocol?
  end

  def test_a_supervised_turn_routes_its_approval_to_us
    ran = go('turn', turn('do it', model: 'gpt-x'), approver: approving(D.allow))
    assert ran.text.start_with?(
      'prompt=do it policy="untrusted" sandbox="workspace-write" model="gpt-x" patches=true;'
    ), ran.text
    assert ran.text.end_with?(' decision=accept refused=-32601'), ran.text
    assert_equal %w[ready approval_requested approval_resolved running output finished], ran.kinds('cmd-1')
    assert ran.outcome.completed?
    refute ran.outcome.failed?
    assert_equal 'thr-new', ran.outcome.session_id
    usage = ran.events.find { |e| e['type'] == 'usage' }
    assert_equal 12, usage.dig('turn', 'total_tokens')
    assert_equal 2, usage.dig('turn', 'cache_read_tokens')
    assert_equal 'end_turn', ran.last_stop
    assert_equal 0, ran.outcome.exit.code
  end

  def test_a_denial_is_declined_and_the_row_closes_with_it
    ran = go('deny', approver: approving(D.deny('not here')))
    assert_includes ran.text, 'decision=decline'
    result = ran.events.find { |e| e['type'] == 'tool_finished' && e['call_id'] == 'cmd-1' }['result']
    assert result['is_error']
    assert_equal 'User denied: not here', result['content'][0]['text']
    refute_includes ran.kinds('cmd-1'), 'running'
  end

  def test_supervised_without_an_approver_declines
    assert_includes go('deny').text, 'decision=decline'
  end

  def test_unattended_threads_never_ask
    assert_includes go('turn', turn('do it', posture: :unattended)).text,
                    'policy="never" sandbox="danger-full-access"'
  end

  def test_an_old_server_gets_no_patch_previews
    ran = go('old')
    assert ran.outcome.completed?, ran.events.inspect
    assert_includes ran.text, 'thread=thr-new resumes=0 unarchives=0 patches=false'
  end

  def test_cancelling_interrupts_the_turn
    ran = go('cancel', cancel_on_text: Cosmos::Llm::CancelToken.new)
    assert ran.outcome.interrupted?
    assert_includes ran.text, 'interrupt=thr-new/turn-1'
    assert_equal 'interrupted', ran.last_stop
  end

  def test_a_stored_thread_is_resumed
    ran = go('resume', turn('do it', resume_session_id: 'thr-old'))
    assert_equal true, ran.outcome.resumed
    assert_equal 'thr-old', ran.outcome.session_id
    assert_includes ran.text, 'thread=thr-old resumes=1 unarchives=0'
  end

  def test_an_archived_thread_is_unarchived_once_then_resumed
    ran = go('archived-once', turn('do it', resume_session_id: 'thr-old'))
    assert_equal true, ran.outcome.resumed
    assert_includes ran.text, 'thread=thr-old resumes=2 unarchives=1'
  end

  def test_a_thread_still_archived_after_unarchiving_is_given_up
    ran = go('archived', turn('do it', resume_session_id: 'thr-old'))
    assert_equal false, ran.outcome.resumed
    assert_equal 'thr-new', ran.outcome.session_id
    assert_includes ran.text, 'thread=thr-new resumes=2 unarchives=1'
    assert ran.outcome.completed?
  end

  def test_a_slow_unarchive_times_out_and_is_given_up
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ran = go('unarchive-slow', turn('do it', resume_session_id: 'thr-old'),
             driver: B::DriverSettings.new(unarchive_timeout_ms: 300))
    assert_equal false, ran.outcome.resumed
    assert_includes ran.text, 'resumes=1 unarchives=1'
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
  end

  def test_a_rejected_resume_starts_a_new_thread
    ran = go('unknown', turn('do it', resume_session_id: 'thr-old'))
    assert_equal false, ran.outcome.resumed
    assert_includes ran.text, 'thread=thr-new resumes=1 unarchives=0'
  end

  def test_a_rejected_resume_reseeds_the_new_thread
    t = turn('next', resume_session_id: 'thr-old')
    inv = B.plan(codex_spec('unknown'), B::Detected.assume('fake-codex', server_bin), t)
    inv = inv.with(protocol: inv.protocol.with(fallback_prompt: 'the whole story'))
    events = []
    outcome = B::Runner.run_invocation(inv, :codex_app_server, events: events)
    assert_equal false, outcome.resumed
    assert_equal({ 'type' => 'session_reseeded', 'backend' => 'fake-codex', 'reasons' => ['resume_rejected'] },
                 events.find { |e| e['type'] == 'session_reseeded' })
    assert_includes events.select { |e| e['type'] == 'text_delta' }.map { |e| e['text'] }.join,
                    'prompt=the whole story'
  end

  def test_a_server_that_lingers_is_terminated
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ran = go('linger', driver: B::DriverSettings.new(exit_grace_ms: 200))
    assert ran.outcome.completed?
    refute ran.outcome.failed?
    assert_equal 15, ran.outcome.exit.signal
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
  end

  # -- the normalizer on recorded frames

  def note(method, params) = B::Frame.json('method' => method, 'params' => params)

  def feed_all(frames)
    s = B::Normalize.for_format(:codex_app_server, backend: 'codex-app-server')
    frames.flat_map { |f| s.feed(f) } + s.finish
  end

  def test_a_turn_with_a_command_streams_in_loop_order
    cmd = { 'type' => 'commandExecution', 'id' => 'c1', 'command' => 'ls', 'status' => 'inProgress' }
    frames = [
      note('thread/started', 'thread' => { 'id' => 'thr' }),
      note('turn/started', 'threadId' => 'thr', 'turn' => { 'id' => 't1' }),
      note('item/reasoning/summaryTextDelta', 'itemId' => 'r1', 'delta' => 'hmm'),
      note('item/completed', 'item' => { 'type' => 'reasoning', 'id' => 'r1', 'summary' => ['hmm'] }),
      note('item/started', 'item' => cmd),
      note('item/commandExecution/outputDelta', 'itemId' => 'c1', 'delta' => "a\n"),
      note('item/completed', 'item' => { 'type' => 'commandExecution', 'id' => 'c1', 'command' => 'ls',
                                         'status' => 'completed', 'aggregatedOutput' => "a\n",
                                         'exitCode' => 0 }),
      note('item/agentMessage/delta', 'itemId' => 'm1', 'delta' => 'Done'),
      note('item/completed', 'item' => { 'type' => 'agentMessage', 'id' => 'm1', 'text' => 'Done' }),
      note('item/completed', 'item' => { 'type' => 'agentMessage', 'id' => 'm2', 'text' => 'Bye' }),
      note('thread/tokenUsage/updated',
           'tokenUsage' => { 'total' => { 'totalTokens' => 30, 'inputTokens' => 20,
                                          'outputTokens' => 10, 'cachedInputTokens' => 5 } }),
      note('turn/completed', 'turn' => { 'id' => 't1', 'status' => 'completed' })
    ]
    events = feed_all(frames)
    assert_equal(%w[turn_started thinking_delta tool_call_started tool_call_ready tool_started tool_output_delta
                    tool_finished text_delta text_delta text_delta usage turn_finished], events.map { |e| e['type'] })
    assert_equal "Done\nBye", events.select { |e| e['type'] == 'text_delta' }.map { |e| e['text'] }.join
    usage = events.find { |e| e['type'] == 'usage' }
    assert_equal [30, 5], [usage.dig('turn', 'total_tokens'), usage.dig('turn', 'cache_read_tokens')]
  end

  def test_a_patch_preview_announces_rows_before_they_run
    changes = [{ 'path' => 'a.rs', 'kind' => { 'type' => 'add' }, 'diff' => '+x' }]
    events = feed_all([
                        note('turn/started', 'turn' => { 'id' => 't1' }),
                        note('item/fileChange/patchUpdated', 'itemId' => 'f1', 'changes' => changes),
                        note('item/started', 'item' => { 'type' => 'fileChange', 'id' => 'f1', 'changes' => changes,
                                                         'status' => 'inProgress' }),
                        note('item/completed', 'item' => { 'type' => 'fileChange', 'id' => 'f1', 'changes' => changes,
                                                           'status' => 'completed' }),
                        note('turn/completed', 'turn' => { 'id' => 't1', 'status' => 'completed' })
                      ])
    ready = events.index { |e| e['type'] == 'tool_call_ready' && e.dig('input', 'kind') == 'add' }
    started = events.index { |e| e['type'] == 'tool_started' && e['call_id'] == 'f1#0' }
    assert_operator ready, :<, started
    finished = events.find { |e| e['type'] == 'tool_finished' && e['call_id'] == 'f1#0' }
    assert_equal 'add a.rs', finished.dig('result', 'content', 0, 'text')
  end

  def test_a_failed_turn_is_an_error_and_a_retried_error_is_not
    events = feed_all([
                        note('turn/started', 'turn' => { 'id' => 't1' }),
                        note('error', 'error' => { 'message' => 'stream disconnected' }, 'willRetry' => true),
                        note('turn/completed', 'turn' => { 'id' => 't1', 'status' => 'failed',
                                                           'error' => { 'message' => 'model overloaded' } })
                      ])
    errors = events.select { |e| e['type'] == 'error' }
    assert_equal(['model overloaded'], errors.map { |e| e['message'] })
  end
end
