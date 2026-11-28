# frozen_string_literal: true

# Fake foreign agents that call our tools over MCP: a port of the agents in
# the Rust crate's tests/mcp_fake.rs. FAKE_MCP_AGENT=acp speaks ACP;
# FAKE_MCP_AGENT=claude acts as Claude Code's -p mode, reading its MCP
# servers from --mcp-config (with --strict-mcp-config) or from .mcp.json in
# its working directory. Either way it starts our server the way a real
# agent starts an MCP server (the relay, as a subprocess), and calls echo
# and paint through it. Nothing calls a model.

require 'json'
require 'open3'

$stdout.sync = true

# A scripted MCP client on a spawned stdio server.
class FakeMcpClient
  CALLS = [['echo', { 'text' => 'hello' }], ['paint', {}]].freeze

  # Starts a server from its config entry: +command+, +args+, and +env+ as
  # a map (.mcp.json) or a list of +{name, value}+ (ACP).
  def initialize(entry)
    env = entry['env'].is_a?(Array) ? entry['env'].to_h { |p| [p['name'], p['value']] } : entry['env'].to_h
    @in, @out, @wait = Open3.popen2(env, entry['command'], *Array(entry['args']))
    @next = 0
  end

  def request(method, params)
    @next += 1
    @in.puts(JSON.generate('jsonrpc' => '2.0', 'id' => @next, 'method' => method, 'params' => params))
    @in.flush
    v = JSON.parse(@out.gets)
    raise "answer #{v['id']} to request #{@next}" unless v['id'] == @next

    v
  end

  # initialize, tools/list, then a tools/call per call; the report line.
  def self.script(entry)
    c = new(entry)
    init = c.request('initialize', 'protocolVersion' => '2025-06-18', 'capabilities' => {},
                                   'clientInfo' => { 'name' => 'fake', 'version' => '0' })
    raise 'no tools capability' unless init.dig('result', 'capabilities', 'tools', 'listChanged') == false

    c.notify('notifications/initialized')
    names = c.request('tools/list', {}).dig('result', 'tools').map { |t| t['name'] }
    results = CALLS.map do |name, args|
      r = c.request('tools/call', 'name' => name, 'arguments' => args)['result']
      "#{r['content'][0]['text']}#{'!' if r['isError']}"
    end
    c.close
    "tools=#{names.join(',')} results=#{results.join('|')}"
  end

  def notify(method) = @in.puts(JSON.generate('jsonrpc' => '2.0', 'method' => method))

  def close
    @in.close
    @wait.value
  end
end

def token_of(entry)
  env = entry['env']
  env.is_a?(Array) ? env.find { |p| p['name'] == 'COSMOS_MCP_TOKEN' }['value'] : env['COSMOS_MCP_TOKEN']
end

def send_msg(value) = $stdout.puts(JSON.generate(value))

# A fake ACP agent that calls our tools during its prompt.
def acp_agent
  servers = nil
  while (line = $stdin.gets)
    msg = JSON.parse(line)
    id = msg['id']
    case msg['method']
    when 'initialize'
      send_msg('jsonrpc' => '2.0', 'id' => id,
               'result' => { 'protocolVersion' => 1, 'agentCapabilities' => { 'loadSession' => false } })
    when 'session/new'
      servers = msg['params']['mcpServers']
      send_msg('jsonrpc' => '2.0', 'id' => id, 'result' => { 'sessionId' => 's1' })
    when 'session/prompt'
      host = servers.find { |s| s['name'] == 'cosmos' }
      text = "servers=#{servers.map { |s| s['name'] }.join(',')} #{FakeMcpClient.script(host)} token=#{token_of(host)}"
      send_msg('jsonrpc' => '2.0', 'method' => 'session/update',
               'params' => { 'sessionId' => 's1', 'update' => { 'sessionUpdate' => 'agent_message_chunk',
                                                                'content' => { 'type' => 'text', 'text' => text } } })
      send_msg('jsonrpc' => '2.0', 'id' => id, 'result' => { 'stopReason' => 'end_turn' })
    end
  end
end

# A fake +claude -p+.
def claude_agent
  $stdin.read
  at = ARGV.index('--mcp-config')
  how = if at
          raise 'no --strict-mcp-config' unless ARGV.include?('--strict-mcp-config')

          file = ARGV[at + 1]
          raise "#{file} is readable by others" unless File.stat(file).mode.nobits?(0o077)

          'flag'
        else
          file = '.mcp.json'
          'file'
        end
  servers = JSON.parse(File.read(file))['mcpServers']
  host = servers['cosmos']
  raise 'not stdio' unless host['type'] == 'stdio'

  text = "config=#{how} servers=#{servers.keys.sort.join(',')} #{FakeMcpClient.script(host)}"
  send_msg('type' => 'system', 'subtype' => 'init', 'session_id' => 'c1', 'model' => 'fake')
  send_msg('type' => 'assistant',
           'message' => { 'id' => 'm1', 'content' => [{ 'type' => 'text', 'text' => text }], 'stop_reason' => nil })
  send_msg('type' => 'result', 'subtype' => 'success', 'is_error' => false,
           'usage' => { 'input_tokens' => 1, 'output_tokens' => 1 })
end

case ENV.fetch('FAKE_MCP_AGENT')
when 'acp' then acp_agent
when 'claude' then claude_agent
end
