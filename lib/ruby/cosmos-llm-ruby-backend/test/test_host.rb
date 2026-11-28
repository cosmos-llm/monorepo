# frozen_string_literal: true

require_relative 'test_helper'
require 'open3'
require 'rbconfig'
require 'timeout'
require 'cosmos/llm/backend/host/loop_agent'

# Being driven (lib/TODO/-1133): a Ruby tool loop behind ACP and
# open-design's JSONL profile, with a scripted peer on the other end of a
# pipe and a scripted model. Ports the backend crate's acp/server.rs tests
# and agent-core's tests/host.rs and golden_host.rs.
class TestHost < Minitest::Test
  include FakeCli

  H = Cosmos::Llm::Backend::Host
  S = Cosmos::Llm::Scripted
  A = Cosmos::Llm::Backend::Acp
  T = Cosmos::Llm::Tool
  AGENT_CORE = File.expand_path('../../rust/cosmos-llm-agent-core', B::DataFiles::GEM_ROOT)

  def core_json(name) = JSON.parse(File.read(File.join(AGENT_CORE, 'tests/golden', name)))

  # -- the IRs

  def test_golden_files_round_trip
    core_json('host_requests.json').each { |h| assert_equal h, H::HostRequest.from_h(h).to_h }
    commands = core_json('profile_commands.json')
    assert_equal(commands, commands.map { |c| H::ProfileCommand.from_h(c).to_h })
    assert_equal(%i[execute cancel probe], commands.map { |c| H::ProfileCommand.from_h(c).type })
    frames = core_json('profile_frames.json')
    assert_equal(frames, frames.map { |f| H::ProfileFrame.from_h(f).to_h })
    assert_raises(ArgumentError) { H::ProfileCommand.from_h('v' => 2, 'type' => 'probe') }
    assert_raises(ArgumentError) { H::ProfileCommand.from_h('v' => 1, 'type' => 'execute', 'request_id' => 'r') }
    assert_raises(ArgumentError) { H::ProfileFrame.from_h('v' => 1, 'type' => 'text', 'content' => 'x') }
  end

  # -- the pure ACP agent side

  def test_our_events_survive_a_round_trip_through_the_acp_normalizer
    events = [{ 'type' => 'turn_started', 'turn' => 1 }, { 'type' => 'thinking_delta', 'text' => 'plan' },
              { 'type' => 'tool_call_started', 'call_id' => 'c1', 'name' => 'bash' },
              { 'type' => 'tool_call_ready', 'call_id' => 'c1', 'name' => 'bash', 'input' => { 'command' => 'ls' } },
              { 'type' => 'tool_started', 'call_id' => 'c1' },
              { 'type' => 'tool_finished', 'call_id' => 'c1', 'result' => B::Normalize.outcome('a.rs') },
              { 'type' => 'text_delta', 'text' => 'Done' }]
    enc = A::Server::UpdateEncoder.new
    n = B::Normalize.for_format(:acp_json_rpc, backend: 'us')
    back = events.flat_map do |e|
      enc.encode(e).flat_map do |u|
        n.feed(B::Frame.json('jsonrpc' => '2.0', 'method' => 'session/update',
                             'params' => { 'sessionId' => 's', 'update' => u }))
      end
    end
    assert_equal 'Done', back.select { |e| e['type'] == 'text_delta' }.map { |e| e['text'] }.join
    assert_includes back, { 'type' => 'thinking_delta', 'text' => 'plan' }
    assert(back.any? do |e|
      e['type'] == 'tool_call_ready' && e['name'] == 'bash' && e['input'] == { 'command' => 'ls' }
    end)
    assert_includes back, { 'type' => 'tool_started', 'call_id' => 'c1' }
    finished = back.find { |e| e['type'] == 'tool_finished' }
    assert_equal ['a.rs', false], [finished.dig('result', 'content', 0, 'text'), finished.dig('result', 'is_error')]
  end

  def test_an_approval_offers_three_options_and_reads_back
    req = Cosmos::Llm::ApprovalRequest.new(call_id: 'c1', tool: 'write', input: { 'file_path' => 'a.txt' })
    p = A::Server.approval_params('s1', req)
    assert_equal 'edit', p.dig('toolCall', 'kind')
    assert_equal [{ 'path' => 'a.txt' }], p.dig('toolCall', 'locations')
    assert_equal(A::Server.approval_options, p['options'].map { |o| A::PermissionOption.from_wire(o) })
    always = A::PermissionOutcome.from_wire('outcome' => { 'outcome' => 'selected', 'optionId' => 'allow_always' })
    assert_equal Cosmos::Llm::Decision.allow_always(Cosmos::Llm::ApprovalScope.tool('write')),
                 A::Server.approval_decision(always, 'write')
    assert_equal :abort, A::Server.approval_decision(A::PermissionOutcome.cancelled, 'write').type
    assert_equal 'cancelled', A::Server.stop_reason(:interrupted)
    assert_nil A::Server.stop_reason(nil)
  end

  def test_a_confirmation_maps_yes_and_no
    q = A::Server.input_question('s', Cosmos::Llm::HumanInputRequest.confirmation('q', 'Ship?'))
    assert_equal Cosmos::Llm::UserAnswer.answered(false), q.answer(A::PermissionOutcome.selected('no'))
    assert_nil A::Server.input_question('s', Cosmos::Llm::HumanInputRequest.form('f', 'Who?', { 'type' => 'object' }))
  end

  # -- a scripted agent

  def tools
    peek = T::Definition.new(:peek) do
      effect :read_only
      execute { 'peeked' }
    end
    dir = @dir
    write = T::Definition.new(:write) do
      string :file_path, required: true
      string :content, required: true
      requires_approval
      execute do |file_path:, content:|
        File.write(File.join(dir, file_path), content)
        "wrote #{file_path}"
      end
    end
    slow = T::Definition.new(:slow) do
      execute do
        100.times { Cosmos::Llm::CancelToken.pause(0.05) }
        'slow done'
      end
    end
    [peek, write, slow, T.ask_user_tool]
  end

  def agent(*steps) = H::LoopAgent.new(client: Cosmos::Llm.new(:scripted, script: S::Script.new(*steps)), tools: tools)

  # An editor on the other end of a pipe.
  class Peer
    attr_reader :seen

    def initialize(agent)
      @to_agent_r, @to_agent = IO.pipe
      @from_agent, @from_agent_w = IO.pipe
      @thread = Thread.new do
        H::AcpHost.new(agent, input: @to_agent_r, output: @from_agent_w).run
      ensure
        @from_agent_w.close
      end
      @seen = []
      @next = 0
    end

    def send_msg(msg) = @to_agent.puts(JSON.generate(msg))

    def line
      Timeout.timeout(10) { JSON.parse(@from_agent.gets) }
    end

    # Sends a request and reads until its response, answering requests the
    # agent makes with the block.
    def call(method, params, &)
      @next += 1
      id = @next
      send_msg('jsonrpc' => '2.0', 'id' => id, 'method' => method, 'params' => params)
      until_response(id, &)
    end

    def until_response(id)
      loop do
        m = line
        return m if m['id'] == id && !m.key?('method')

        if m['method'] == 'session/request_permission'
          send_msg('jsonrpc' => '2.0', 'id' => m['id'], 'result' => yield(m))
        else
          @seen << m
        end
      end
    end

    def updates(kind) = @seen.filter_map { |m| m.dig('params', 'update') }.select { |u| u['sessionUpdate'] == kind }

    def text = updates('agent_message_chunk').map { |u| u.dig('content', 'text') }.join

    def close
      @to_agent.close
      @thread.join(10)
    end
  end

  def new_session(peer) = peer.call('session/new', 'cwd' => @dir, 'mcpServers' => [])['result']['sessionId']

  def prompt(sid, text) = { 'sessionId' => sid, 'prompt' => [{ 'type' => 'text', 'text' => text }] }

  def selected(id) = { 'outcome' => { 'outcome' => 'selected', 'optionId' => id } }

  # -- ACP

  def test_an_acp_prompt_streams_updates_and_ends_the_turn
    p = Peer.new(agent(S.tool_call(:peek), 'hello'))
    init = p.call('initialize', 'protocolVersion' => 1)
    assert_equal true, init.dig('result', 'agentCapabilities', 'loadSession')
    sid = new_session(p)
    r = p.call('session/prompt', prompt(sid, 'look'))
    assert_equal 'end_turn', r.dig('result', 'stopReason'), r.inspect
    assert_kind_of Hash, r.dig('result', 'usage')
    assert_equal 'hello', p.text
    calls = p.updates('tool_call')
    assert_equal(['peek'], calls.map { |u| u['title'] })
    done = p.updates('tool_call_update').select { |u| u['status'] == 'completed' }
    assert_equal 'peeked', done[0].dig('content', 0, 'content', 'text')
    # Unknown methods are refused.
    assert_equal(-32_601, p.call('fs/whatever', {}).dig('error', 'code'))
  ensure
    p&.close
  end

  def test_an_approval_goes_to_the_editor
    [['allow_once', true], ['reject_once', false]].each do |option, written|
      FileUtils.rm_f(File.join(@dir, 'a.txt'))
      p = Peer.new(agent(S.tool_call(:write, file_path: 'a.txt', content: "hi\n"), 'done'))
      sid = new_session(p)
      r = p.call('session/prompt', prompt(sid, 'write it')) do |m|
        assert_equal 'edit', m.dig('params', 'toolCall', 'kind')
        assert_equal 'a.txt', m.dig('params', 'toolCall', 'locations', 0, 'path')
        assert_equal(%w[allow_once allow_always reject_once], m.dig('params', 'options').map { |o| o['optionId'] })
        selected(option)
      end
      assert_equal 'end_turn', r.dig('result', 'stopReason')
      assert_equal written, File.exist?(File.join(@dir, 'a.txt')), option
      p.close
    end
  end

  def test_an_ask_user_choice_is_a_permission_request
    p = Peer.new(agent(S.tool_call(:ask_user, prompt: 'Which palette?', kind: 'choice', options: %w[dusk neon]),
                       'neon it is'))
    sid = new_session(p)
    r = p.call('session/prompt', prompt(sid, 'pick')) do |m|
      assert_equal 'Which palette?', m.dig('params', 'toolCall', 'title')
      assert_equal(%w[dusk neon Decline], m.dig('params', 'options').map { |o| o['name'] })
      selected('option_1')
    end
    assert_equal 'end_turn', r.dig('result', 'stopReason')
    finished = p.updates('tool_call_update').find { |u| u['status'] == 'completed' }
    assert_includes finished.dig('content', 0, 'content', 'text'), 'neon'
  ensure
    p&.close
  end

  def test_cancelling_ends_the_prompt_cancelled
    p = Peer.new(agent(S.tool_call(:slow), 'never'))
    sid = new_session(p)
    p.send_msg('jsonrpc' => '2.0', 'id' => 99, 'method' => 'session/prompt', 'params' => prompt(sid, 'wait'))
    loop { break if p.line.dig('params', 'update', 'status') == 'in_progress' }
    p.send_msg('jsonrpc' => '2.0', 'method' => 'session/cancel', 'params' => { 'sessionId' => sid })
    r = p.until_response(99)
    assert_equal 'cancelled', r.dig('result', 'stopReason'), r.inspect
  ensure
    p&.close
  end

  def test_a_session_is_loaded_with_its_history_or_refused
    p = Peer.new(agent('first answer', 'second answer'))
    sid = new_session(p)
    p.call('session/prompt', prompt(sid, 'remember this'))
    p.seen.clear
    r = p.call('session/load', 'sessionId' => sid, 'cwd' => @dir, 'mcpServers' => [])
    refute r.key?('error'), r.inspect
    assert_equal 'remember this', p.updates('user_message_chunk')[0].dig('content', 'text')
    assert_equal 'first answer', p.text
    r = p.call('session/prompt', prompt(sid, 'and now'))
    assert_equal 'end_turn', r.dig('result', 'stopReason')
    r = p.call('session/load', 'sessionId' => 'nope', 'cwd' => @dir, 'mcpServers' => [])
    assert_kind_of String, r.dig('error', 'message')
  ensure
    p&.close
  end

  def test_the_model_can_be_set
    p = Peer.new(agent)
    sid = new_session(p)
    assert_equal({}, p.call('session/set_model', 'sessionId' => sid, 'modelId' => 'm-2')['result'])
    assert_equal({}, p.call('session/set_config_option', 'sessionId' => sid, 'configId' => 'model',
                                                         'value' => 'm-3')['result'])
    assert_equal(-32_602, p.call('session/set_model', 'sessionId' => 'other', 'modelId' => 'x').dig('error', 'code'))
  ensure
    p&.close
  end

  # -- the JSONL profile

  # A host on the other end of a pipe.
  class Host
    def initialize(agent)
      @to_agent_r, @to_agent = IO.pipe
      @from_agent, @from_agent_w = IO.pipe
      @thread = Thread.new do
        H::ProfileHost.new(agent, input: @to_agent_r, output: @from_agent_w, default_provider: 'mock').run
      ensure
        @from_agent_w.close
      end
    end

    def send_cmd(hash) = @to_agent.puts(JSON.generate({ 'v' => 1 }.merge(hash)))

    def raw(line) = @to_agent.puts(line)

    def frame
      line = Timeout.timeout(10) { @from_agent.gets }
      line && H::ProfileFrame.from_h(JSON.parse(line))
    end

    def rest
      out = []
      while (f = frame)
        out << f
      end
      out
    end

    def close
      @to_agent.close unless @to_agent.closed?
      @thread.join(10)
    end
  end

  def execute(id, **extra)
    { 'type' => 'execute', 'request_id' => id, 'cwd' => @dir, 'prompt' => 'go',
      'mcp_servers' => [] }.merge(extra)
  end

  def test_the_profile_answers_probe_then_streams_a_turn_ending_in_result
    h = Host.new(agent(S.tool_call(:peek), 'all done'))
    assert_equal :ready, h.frame.type
    h.send_cmd('type' => 'probe')
    probe = h.frame
    assert_equal [:probe, 'open-design', 1], [probe.type, probe['runtime'], probe['protocol_version']]
    assert probe['capabilities']['session_resume'] && probe['capabilities']['session_cancel']
    h.raw('{"v":1,"type":"launch"}')
    bad = h.frame
    assert_equal [:protocol_error, 'DSH_PROFILE_INVALID_COMMAND'], [bad.type, bad['code']]
    h.send_cmd(execute('r1'))
    frames = h.rest
    session = frames.find { |f| f.type == :session }
    assert_equal false, session['resumed']
    assert(frames.any? { |f| f.type == :tool_call && f['name'] == 'peek' && f['arguments'] == '{}' })
    assert(frames.any? { |f| f.type == :tool_result && f['name'] == 'peek' && f['is_error'] == false })
    assert(frames.any? { |f| f.type == :usage && f['provider'] == 'mock' })
    last = frames.last
    assert_equal [:result, 'r1', 'completed', session['session_id'], 'all done', 'finished'],
                 [last.type, last['request_id'], last['status'], last['session_id'], last['output'],
                  last['stop_reason']]
  ensure
    h&.close
  end

  def test_cancel_mid_turn_gives_a_cancelled_result
    h = Host.new(agent(S.tool_call(:slow), 'never'))
    h.frame
    h.send_cmd(execute('r1'))
    loop { break if h.frame.type == :tool_call }
    # One run per process.
    h.send_cmd(execute('r2'))
    busy = h.frame
    assert_equal [:protocol_error, 'DSH_PROFILE_BUSY', 'r2'], [busy.type, busy['code'], busy['request_id']]
    h.send_cmd('type' => 'cancel', 'request_id' => 'r1')
    last = h.rest.last
    assert_equal [:result, 'cancelled'], [last.type, last['status']]
  ensure
    h&.close
  end

  def test_a_cancel_before_execute_is_kept
    h = Host.new(agent)
    h.frame
    h.send_cmd('type' => 'cancel', 'request_id' => 'r1')
    h.send_cmd(execute('r1'))
    frames = h.rest
    assert_equal([[:result, 'cancelled']], frames.map { |f| [f.type, f['status']] })
  ensure
    h&.close
  end

  def test_an_unknown_resume_is_rejected
    h = Host.new(agent)
    h.frame
    h.send_cmd(execute('r1', 'resume_session_id' => 'missing'))
    frames = h.rest
    assert_equal 1, frames.size
    f = frames.first
    assert_equal [:result, 'failed', true, 'DSH_PROFILE_RESUME_REJECTED'],
                 [f.type, f['status'], f['resume_rejected'], f['error']['code']]
  ensure
    h&.close
  end

  # -- the command line

  def test_the_host_executable_serves_the_profile_on_stdio
    agent_file = File.join(@dir, 'agent.rb')
    File.write(agent_file, <<~RUBY)
      require 'cosmos/llm/backend/host/loop_agent'
      script = Cosmos::Llm::Scripted::Script.new('hello from the exe')
      Cosmos::Llm::Backend::Host::LoopAgent.new(client: Cosmos::Llm.new(:scripted, script: script), tools: [])
    RUBY
    exe = File.expand_path('../exe/cosmos-llm-host', __dir__)
    input = "#{JSON.generate({ 'v' => 1 }.merge(execute('r1')))}\n"
    out, err, status = Open3.capture3(RbConfig.ruby, exe, '--protocol', 'dsh-profile', '--agent', agent_file,
                                      stdin_data: input)
    assert status.success?, err
    frames = out.lines.map { |l| H::ProfileFrame.from_h(JSON.parse(l)) }
    assert_equal %i[ready session text usage result], frames.map(&:type)
    assert_equal 'hello from the exe', frames.last['output']
    probe, = Open3.capture2(RbConfig.ruby, exe, '--probe')
    assert_equal :probe, H::ProfileFrame.from_h(JSON.parse(probe)).type
  end
end
