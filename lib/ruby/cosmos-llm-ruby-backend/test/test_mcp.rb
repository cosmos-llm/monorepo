# frozen_string_literal: true

require_relative 'test_helper'
require 'rbconfig'
require 'stringio'
require 'cosmos/llm/backend/tool_server'
require 'cosmos/llm/observe'
require 'cosmos/llm/mcp'

# Tool bundles, their lowering per backend, and our tools served over MCP
# to fake foreign agents (test/fake_mcp_agent.rb). Ports the Rust crate's
# mcp/bundle.rs, mcp/inject.rs and mcp/server.rs tests, the launch.rs MCP
# tests and tests/mcp_fake.rs.
class TestMcp < Minitest::Test
  include FakeCli

  M = Cosmos::Llm::Backend::Mcp
  D = Cosmos::Llm::Decision
  T = Cosmos::Llm::Tool
  AGENT = File.expand_path('fake_mcp_agent.rb', __dir__)

  def bundle
    relay = M::McpServerSpec.stdio('cosmos', '/bin/relay', args: ['--x'], env: { 'TOKEN' => 't"1' })
    M::ToolBundle.new(mcp_servers: [relay,
                                    M::McpServerSpec.http('docs', 'http://127.0.0.1:9/mcp', headers: { 'A' => 'b' })])
  end

  # -- the IRs

  def test_golden_files_round_trip
    b = RustCrate.json('tests/golden/tool_bundle.json')
    parsed = M::ToolBundle.from_h(b)
    assert_equal b, parsed.to_h
    l = RustCrate.json('tests/golden/mcp_lowering_claude.json')
    assert_equal l, M::McpLowering.from_h(l).to_h
    assert_equal l, M.lower(parsed, :claude_mcp_json).to_h
  end

  def test_names_are_sanitized_and_duplicates_merged_or_refused
    b = M::ToolBundle.new(mcp_servers: [M::McpServerSpec.stdio('my crm', 'crm'),
                                        M::McpServerSpec.stdio('my.crm', 'crm')])
    assert_equal ['my_crm'], b.checked.mcp_servers.map(&:name)
    two = M::ToolBundle.new(mcp_servers: [M::McpServerSpec.stdio('a', 'one'), M::McpServerSpec.stdio('a', 'two')])
    assert_equal :duplicate_name, assert_raises(M::McpError) { two.checked }.kind
    assert_equal :bad_name, assert_raises(M::McpError) {
      M::ToolBundle.new(mcp_servers: [M::McpServerSpec.stdio('..', 'x')]).checked
    }.kind
    assert_equal :incomplete, assert_raises(M::McpError) {
      M::ToolBundle.new(mcp_servers: [M::McpServerSpec.stdio('x', ' ')]).checked
    }.kind
  end

  def test_local_tools_need_exactly_one_host
    b = M::ToolBundle.new(local_tools: [{ 'name' => 'read', 'description' => '', 'parameters' => [] }])
    assert_equal :local_tools_unserved, assert_raises(M::McpError) { b.checked }.kind
    b = b.server(M::McpServerSpec.stdio('cosmos', 'relay', host: true))
    b.checked
    b = b.server(M::McpServerSpec.stdio('cosmos2', 'relay', host: true))
    assert_equal :two_hosts, assert_raises(M::McpError) { b.checked }.kind
  end

  # -- lowering

  def test_claude_gets_an_mcp_json
    l = M.lower(bundle, :claude_mcp_json)
    assert_empty l.env
    assert_empty l.args
    assert_equal({ 'mcpServers' => {
                   'cosmos' => { 'type' => 'stdio', 'command' => '/bin/relay', 'args' => ['--x'],
                                 'env' => { 'TOKEN' => 't"1' } },
                   'docs' => { 'type' => 'http', 'url' => 'http://127.0.0.1:9/mcp', 'headers' => { 'A' => 'b' } }
                 } }, l.files[0].contents)
  end

  def test_acp_gets_session_fields
    assert_equal [{ 'name' => 'cosmos', 'command' => '/bin/relay', 'args' => ['--x'],
                    'env' => [{ 'name' => 'TOKEN', 'value' => 't"1' }] },
                  { 'type' => 'http', 'name' => 'docs', 'url' => 'http://127.0.0.1:9/mcp',
                    'headers' => [{ 'name' => 'A', 'value' => 'b' }] }],
                 M.lower(bundle, :acp_merge).protocol_fields['mcpServers']
  end

  def test_opencode_gets_config_content
    v = JSON.parse(M.lower(bundle, :opencode_env_content).env[M::OPENCODE_CONFIG_ENV])
    assert_equal({ 'type' => 'local', 'command' => ['/bin/relay', '--x'], 'environment' => { 'TOKEN' => 't"1' },
                   'enabled' => true }, v['mcp']['cosmos'])
    assert_equal 'remote', v['mcp']['docs']['type']
  end

  def test_codex_gets_config_overrides_for_stdio_only
    err = assert_raises(M::McpError) { M.lower(bundle, :codex_config_args) }
    assert_equal [:transport, 'docs'], [err.kind, err.server]
    only = M::ToolBundle.new(mcp_servers: [bundle.mcp_servers[0]])
    assert_equal ['-c', 'mcp_servers.cosmos.command="/bin/relay"', '-c', 'mcp_servers.cosmos.args=["--x"]',
                  '-c', 'mcp_servers.cosmos.env={"TOKEN" = "t\"1"}'], M.lower(only, :codex_config_args).args
  end

  def test_empty_bundles_lower_to_nothing_and_unsupported_backends_refuse
    assert M.lower(M::ToolBundle.new, :none).empty?
    assert_equal :unsupported, assert_raises(M::McpError) { M.lower(bundle, :none) }.kind
  end

  def test_files_merge_into_existing_ones_and_are_put_back
    l = M.lower(bundle, :claude_mcp_json)
    path = File.join(@dir, M::CLAUDE_MCP_FILE)
    # A new file is removed afterwards.
    w = M.write_files(@dir, l.files)
    assert File.exist?(path)
    w.restore
    refute File.exist?(path)
    # An existing one is merged, then restored byte for byte.
    original = "{\"mcpServers\": {\"mine\": {\"command\": \"x\"}}, \"other\": 1}\n"
    File.write(path, original)
    w = M.write_files(@dir, l.files)
    during = JSON.parse(File.read(path))
    assert_equal ['x', '/bin/relay', 1],
                 [during.dig('mcpServers', 'mine', 'command'), during.dig('mcpServers', 'cosmos', 'command'),
                  during['other']]
    w.restore
    assert_equal original, File.read(path)
    # Something that is not an object is left alone.
    File.write(path, 'not json')
    assert_equal :not_an_object, assert_raises(M::InjectError) { M.write_files(@dir, l.files) }.kind
    assert_equal 'not json', File.read(path)
    escape = [M::InjectedFile.new(path: '../x.json', contents: {})]
    assert_equal :outside, assert_raises(M::InjectError) { M.write_files(@dir, escape) }.kind
  end

  # -- planning

  def crm = M::ToolBundle.new(mcp_servers: [M::McpServerSpec.stdio('crm', '/bin/crm', env: { 'K' => 'v' })])

  def reg = B::Registry.builtin

  def test_planning_lowers_the_bundle_per_backend
    found = B::Detected.assume('x', '/bin/x')
    t = turn('go', posture: :unattended, tools: crm)
    assert_equal t, B::Turn.from_h(JSON.parse(JSON.generate(t.to_h)))
    codex = B.plan(reg['codex'], found, t)
    assert_equal(['-c', 'mcp_servers.crm.command="/bin/crm"', '-c', 'mcp_servers.crm.args=[]',
                  '-c', 'mcp_servers.crm.env={"K" = "v"}'], codex.args.each_cons(6).find { |a| a.first == '-c' })
    inv = B.plan(acp_spec, found, t)
    assert_equal 'crm', inv.protocol.mcp_servers[0]['name']
    assert_equal inv, B::Invocation.from_h(JSON.parse(JSON.generate(inv.to_h)))
    oc = B.plan(reg['opencode'], found, t)
    assert_includes oc.env.fetch(M::OPENCODE_CONFIG_ENV), '"crm"'
    err = assert_raises(B::McpRefused) { B.plan(reg['gemini'], found, t) }
    assert_equal :unsupported, err.error.kind
  end

  def test_claude_gets_a_private_strict_config_by_default
    found = B::Detected.assume('claude', '/bin/claude')
    t = turn('go', posture: :unattended, tools: crm)
    inv = B.plan(reg['claude'], found, t)
    assert_empty inv.files
    assert_equal ['--mcp-config', inv.mcp_config.path, '--strict-mcp-config'], inv.args.last(3)
    refute inv.mcp_config.path.start_with?(@dir)
    assert_equal({ 'mcpServers' => { 'crm' => { 'type' => 'stdio', 'command' => '/bin/crm', 'args' => [],
                                                'env' => { 'K' => 'v' } } } }, JSON.parse(inv.mcp_config.contents))
    assert_equal inv, B::Invocation.from_h(JSON.parse(JSON.generate(inv.to_h)))
    legacy = B.plan(reg['claude'], found, t, claude_mcp: :mcp_json)
    assert_nil legacy.mcp_config
    assert_equal ['.mcp.json'], legacy.files.map(&:path)
    refute_includes legacy.args, '--mcp-config'
  end

  # -- the server, in process

  def registry
    r = T::Registry.new
    r.register(T::Definition.new(:echo) do
      description 'Echoes'
      string :text, required: true, description: 'what'
      effect :read_only
      idempotent
      execute { |text:| text }
    end)
    r.register(T::Definition.new(:paint) do
      effect :mutating
      billable
      execute { 'painted' }
    end)
    r
  end

  def req(id, method, params = {}) = { 'jsonrpc' => '2.0', 'id' => id, 'method' => method, 'params' => params }

  def session(server, requests)
    input = StringIO.new(requests.map { |r| "#{JSON.generate(r)}\n" }.join)
    output = StringIO.new
    server.serve(input, output)
    output.string.lines.map { |l| JSON.parse(l) }
  end

  def test_lists_and_calls_local_tools
    server = M::ToolServer.new(registry, approver: ->(_) { D.allow })
    out = session(server, [req(1, 'initialize', 'protocolVersion' => '2025-03-26'),
                           { 'jsonrpc' => '2.0', 'method' => 'notifications/initialized' },
                           req(2, 'tools/list'),
                           req(3, 'tools/call', 'name' => 'echo', 'arguments' => { 'text' => 'hi' }),
                           req(4, 'tools/call', 'name' => 'nope'), req(5, 'resources/list')])
    by_id = ->(id) { out.find { |m| m['id'] == id } }
    assert_equal '2025-03-26', by_id.call(1).dig('result', 'protocolVersion')
    tools = by_id.call(2).dig('result', 'tools')
    assert_equal 'echo', tools[0]['name']
    assert_equal ['text'], tools[0].dig('inputSchema', 'required')
    assert_equal({ 'readOnlyHint' => true, 'destructiveHint' => false, 'idempotentHint' => true },
                 tools[0]['annotations'])
    assert_equal true, tools[1].dig('_meta', 'cosmos/billable')
    assert_equal true, tools[1].dig('annotations', 'destructiveHint')
    assert_equal({ 'content' => [{ 'type' => 'text', 'text' => 'hi' }], 'isError' => false }, by_id.call(3)['result'])
    assert_equal B::JsonRpc::INVALID_PARAMS, by_id.call(4).dig('error', 'code')
    assert_equal B::JsonRpc::METHOD_NOT_FOUND, by_id.call(5).dig('error', 'code')
    assert_equal 5, out.size
  end

  def test_calls_go_through_the_approver_and_send_events
    approver = lambda do |r|
      r.hints.destructive ? D.deny('no painting') : D.allow_always(Cosmos::Llm::ApprovalScope.tool(r.tool))
    end
    events = []
    abort = Cosmos::Llm::CancelToken.new
    server = M::ToolServer.new(registry, approver: approver, backend: 'claude', events: ->(e) { events << e },
                                         abort: abort)
    out = session(server, [req(1, 'tools/call', 'name' => 'paint', 'arguments' => {})])
    out += session(server, [req(2, 'tools/call', 'name' => 'echo', 'arguments' => { 'text' => 'a' })])
    out += session(server, [req(3, 'tools/call', 'name' => 'echo', 'arguments' => { 'text' => 'b' })])
    paint = out.find { |m| m['id'] == 1 }['result']
    assert_equal [true, 'User denied: no painting'], [paint['isError'], paint['content'][0]['text']]
    asked = events.select { |e| e['type'] == 'approval_requested' }.map { |e| e['request'] }
    # The second echo is covered by the first one's grant.
    assert_equal 2, asked.size, events.inspect
    assert(asked.all? { |r| r['origin'] == { 'type' => 'served', 'id' => 'claude' } })
    assert_equal(2, events.count { |e| e['type'] == 'tool_started' })
    assert_equal(3, events.count { |e| e['type'] == 'tool_finished' })
    assert_equal({ 'type' => 'served', 'id' => 'claude' }, events.first['origin'])
    refute abort.cancelled?
  end

  def test_an_abort_refuses_later_calls_and_cancels
    abort = Cosmos::Llm::CancelToken.new
    server = M::ToolServer.new(registry, approver: ->(_) { D.abort }, abort: abort)
    out = session(server, [req(1, 'tools/call', 'name' => 'echo', 'arguments' => { 'text' => 'a' })])
    out += session(server, [req(2, 'tools/call', 'name' => 'echo', 'arguments' => { 'text' => 'b' })])
    assert_equal(['User aborted the run.', M::ToolServer::ABORTED], out.map do |m|
      m.dig('result', 'content', 0, 'text')
    end)
    assert server.aborted?
    assert abort.cancelled?
  end

  # -- over the loopback listener and the relay

  def relay = @relay ||= write_script('relay', %(exec "#{RbConfig.ruby}" "#{M::ServerHandle.relay_path}"))

  def test_a_local_tool_is_listed_and_callable_from_the_mcp_client_gem
    server = M::ToolServer.new(registry, approver: ->(r) { r.hints.destructive ? D.deny('not today') : D.allow })
    handle = server.listen
    entry = handle.entry(relay)
    client = Cosmos::Llm::MCP::Server.new(command: entry.transport.command, env: entry.transport.env, name: 'cosmos',
                                          requires_approval: :never, trusted: true)
    assert_equal(%w[echo paint], client.tools.map { |t| t.name.to_s })
    assert_equal 'hello', client.call(:echo, text: 'hello').text
    denied = client.call(:paint)
    assert denied.is_error
    assert_includes denied.text, 'User denied: not today'
  ensure
    client&.close
    handle&.close
  end

  def test_a_connection_without_the_token_is_dropped
    handle = M::ToolServer.new(registry, approver: nil).listen
    host, _, port = handle.addr.rpartition(':')
    sock = TCPSocket.new(host, port.to_i)
    sock.write("wrong\n#{JSON.generate(req(1, 'ping'))}\n")
    assert_nil sock.wait_readable(5) && sock.gets
  ensure
    sock&.close
    handle&.close
  end

  # -- end to end with fake agents

  def agent_bin(name) = write_script(name, %(exec "#{RbConfig.ruby}" "#{AGENT}" "$@"))

  def acp_spec
    spec('id' => 'fake-acp', 'bins' => ['fake-acp'], 'args' => [], 'prompt_delivery' => { 'methods' => ['protocol'] },
         'stream_format' => 'acp_json_rpc', 'approvals' => 'routed', 'mcp_injection' => 'acp_merge',
         'env' => { 'FAKE_MCP_AGENT' => 'acp' })
  end

  def claude_spec = reg['claude'].with(env: { 'FAKE_MCP_AGENT' => 'claude' })

  # Runs +spec+ with our server in the bundle, plus +extra+ servers.
  def go(spec, posture, extra: [], **)
    events = []
    lock = Mutex.new
    sink = ->(e) { lock.synchronize { events << e } }
    approver = ->(r) { r.hints.destructive ? D.deny('not today') : D.allow }
    server = M::ToolServer.new(registry, approver: approver, backend: spec.id, events: sink)
    handle = server.listen
    b = handle.bundle(relay)
    extra.each { |s| b = b.server(s) }
    t = turn('use the tools', posture: posture, tools: b)
    outcome = B.run(spec, B::Detected.assume(spec.id, agent_bin(spec.id)), t, **, &sink)
    assert outcome.completed?, events.inspect
    refute outcome.failed?, events.inspect
    [events, handle]
  ensure
    handle&.close
  end

  def text(events) = events.select { |e| e['type'] == 'text_delta' }.map { |e| e['text'] }.join

  # The served calls were approved by our approver, and the agent saw the
  # results: the allowed one ran, the destructive one was denied.
  def check_served(events, backend)
    asked = events.select { |e| e['type'] == 'approval_requested' }.map { |e| e['request'] }
    assert_equal %w[echo paint], asked.map { |r| r['tool'] }, events.inspect
    assert(asked.all? { |r| r['origin'] == { 'type' => 'served', 'id' => backend } })
    assert_includes text(events), 'tools=echo,paint results=hello|User denied: not today!'
  end

  def test_an_acp_agent_calls_our_tools_through_our_approver
    events, = go(acp_spec, :supervised, extra: [M::McpServerSpec.stdio('other', '/bin/true')])
    check_served(events, 'fake-acp')
    assert_includes text(events), 'servers=cosmos,other '
  end

  def test_claude_gets_a_strict_mcp_config_that_is_removed_after_the_run
    before = Dir.children(Dir.tmpdir).grep(/\Acosmos-mcp-/)
    events, = go(claude_spec, :unattended)
    check_served(events, 'claude')
    assert_includes text(events), 'config=flag servers=cosmos '
    refute File.exist?(File.join(@dir, M::CLAUDE_MCP_FILE))
    assert_equal before, Dir.children(Dir.tmpdir).grep(/\Acosmos-mcp-/)
  end

  def test_claude_gets_an_mcp_json_that_is_removed_after_the_run
    events, = go(claude_spec, :unattended, claude_mcp: :mcp_json)
    check_served(events, 'claude')
    assert_includes text(events), 'config=file servers=cosmos '
    refute File.exist?(File.join(@dir, M::CLAUDE_MCP_FILE))
  end

  def test_a_users_mcp_json_is_merged_and_put_back
    path = File.join(@dir, M::CLAUDE_MCP_FILE)
    original = "{\"mcpServers\": {\"mine\": {\"command\": \"mine-mcp\"}}}\n"
    File.write(path, original)
    events, = go(claude_spec, :unattended, claude_mcp: :mcp_json)
    assert_includes text(events), 'servers=cosmos,mine '
    assert_equal original, File.read(path)
  end

  def test_the_bearer_token_never_reaches_an_exported_trace
    events, handle = go(acp_spec, :supervised)
    token = handle.token
    # The agent echoed the token it was given, so the raw stream has it.
    assert_includes JSON.generate(events), token
    o = Cosmos::Llm::Observe
    redactor = o::AgentEventRedactor.new(redactor: handle.redactor(o::Redactor.builtin))
    trace = o::TraceBuilder.new('run-1', redactor: redactor)
    events.each { |e| trace.push(e) }
    exporter = o::JsonlExporter.new(StringIO.new)
    exporter.export(trace.take_batch)
    exported = exporter.io.string
    refute_includes exported, token
    assert_includes exported, '[REDACTED:mcp_token]'
  end
end
