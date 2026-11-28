# frozen_string_literal: true

# A small MCP server for the tests, speaking newline-delimited JSON-RPC on
# stdio. Its tools/list entries have the shape the Rust ToolServer
# (cosmos-llm-backend/src/mcp/server.rs) writes: annotations with
# readOnlyHint, destructiveHint and idempotentHint, and billable under
# _meta["cosmos/billable"]. Its tools/call results are text blocks with
# isError, as that server sends them.
#
# Environment:
#   FAKE_MCP_VERSION  the protocolVersion to answer with (default: the asked one)
#   FAKE_MCP_PAGE     tools per tools/list page (default: all on one page)

require 'json'

$stdout.sync = true

# Not frozen: the grow tool adds to it.
TOOLS = [ # rubocop:disable Style/MutableConstant
  { 'name' => 'echo', 'description' => 'Echoes text',
    'inputSchema' => { 'type' => 'object', 'properties' => { 'text' => { 'type' => 'string' } },
                       'required' => ['text'] },
    'annotations' => { 'readOnlyHint' => true, 'destructiveHint' => false, 'idempotentHint' => true } },
  { 'name' => 'paint', 'description' => 'Paints a picture',
    'inputSchema' => { 'type' => 'object', 'properties' => { 'subject' => { 'type' => 'string' } } },
    'annotations' => { 'readOnlyHint' => false, 'destructiveHint' => true, 'idempotentHint' => false },
    '_meta' => { 'cosmos/billable' => true } },
  { 'name' => 'add_note', 'description' => 'Adds a note',
    'inputSchema' => { 'type' => 'object',
                       'properties' => { 'owner' => { 'type' => 'string' }, 'text' => { 'type' => 'string' } },
                       'required' => %w[owner text] },
    'annotations' => { 'readOnlyHint' => false, 'destructiveHint' => false } },
  { 'name' => 'untagged', 'description' => 'Has no annotations', 'inputSchema' => { 'type' => 'object' } },
  { 'name' => 'image', 'description' => 'Returns an image', 'inputSchema' => { 'type' => 'object' },
    'annotations' => { 'readOnlyHint' => true } },
  { 'name' => 'fail', 'description' => 'Always fails', 'inputSchema' => { 'type' => 'object' },
    'annotations' => { 'readOnlyHint' => true } },
  { 'name' => 'slow', 'description' => 'Takes a while', 'inputSchema' => { 'type' => 'object' },
    'annotations' => { 'readOnlyHint' => true } },
  { 'name' => 'progress', 'description' => 'Reports progress', 'inputSchema' => { 'type' => 'object' },
    'annotations' => { 'readOnlyHint' => true } },
  { 'name' => 'crash', 'description' => 'Exits the server', 'inputSchema' => { 'type' => 'object' },
    'annotations' => { 'readOnlyHint' => true } },
  { 'name' => 'grow', 'description' => 'Adds a tool', 'inputSchema' => { 'type' => 'object' },
    'annotations' => { 'readOnlyHint' => false, 'destructiveHint' => false } },
  { 'name' => 'dotted.name', 'description' => 'A name providers reject', 'inputSchema' => { 'type' => 'object' },
    'annotations' => { 'readOnlyHint' => true } }
]

def send_message(message) = $stdout.puts(JSON.generate(message))
def ok(id, result) = send_message('jsonrpc' => '2.0', 'id' => id, 'result' => result)

def error(id, code, message)
  send_message('jsonrpc' => '2.0', 'id' => id, 'error' => { 'code' => code, 'message' => message })
end

def text(value, is_error: false) = { 'content' => [{ 'type' => 'text', 'text' => value }], 'isError' => is_error }

def list_tools(id, params)
  page = ENV['FAKE_MCP_PAGE']&.to_i
  return ok(id, 'tools' => TOOLS) unless page

  start = params['cursor'].to_i
  result = { 'tools' => TOOLS[start, page] }
  result['nextCursor'] = (start + page).to_s if start + page < TOOLS.size
  ok(id, result)
end

def call_tool(id, params)
  args = params['arguments'] || {}
  case params['name']
  when 'echo' then ok(id, text(args['text'].to_s))
  when 'paint' then ok(id, text("painted #{args['subject']}"))
  when 'add_note' then ok(id, text("#{args['owner']}: #{args['text']}"))
  when 'untagged' then ok(id, text('untagged ran'))
  when 'image'
    ok(id, 'content' => [{ 'type' => 'text', 'text' => 'a dot' },
                         { 'type' => 'image', 'mimeType' => 'image/png', 'data' => 'iVBORw0KGgo=' }])
  when 'fail' then ok(id, text('no such thing', is_error: true))
  when 'slow'
    sleep 1.5
    ok(id, text('done'))
  when 'progress'
    token = params.dig('_meta', 'progressToken')
    [1, 2].each do |n|
      send_message('jsonrpc' => '2.0', 'method' => 'notifications/progress',
                   'params' => { 'progressToken' => token, 'progress' => n, 'total' => 2, 'message' => "step #{n}" })
    end
    ok(id, text('progressed'))
  when 'crash'
    warn 'fake server: crashing on purpose'
    exit! 3
  when 'grow'
    TOOLS << { 'name' => 'grown', 'description' => 'Added later', 'inputSchema' => { 'type' => 'object' },
               'annotations' => { 'readOnlyHint' => true } }
    send_message('jsonrpc' => '2.0', 'method' => 'notifications/tools/list_changed')
    ok(id, text('grew'))
  when 'dotted.name' then ok(id, text('dotted ran'))
  when 'grown' then ok(id, text('grown ran'))
  else error(id, -32_602, "unknown tool: #{params['name']}")
  end
end

def answer(id, method, params)
  case method
  when 'initialize'
    ok(id, 'protocolVersion' => ENV['FAKE_MCP_VERSION'] || params['protocolVersion'],
           'capabilities' => { 'tools' => { 'listChanged' => true }, 'resources' => {}, 'prompts' => {} },
           'serverInfo' => { 'name' => 'fake', 'version' => '1.0' }, 'instructions' => 'Be nice.')
  when 'ping' then ok(id, {})
  when 'tools/list' then list_tools(id, params)
  when 'tools/call' then call_tool(id, params)
  when 'resources/list'
    ok(id, 'resources' => [{ 'uri' => 'file:///readme', 'name' => 'readme', 'mimeType' => 'text/plain' }])
  when 'resources/templates/list'
    ok(id, 'resourceTemplates' => [{ 'uriTemplate' => 'file:///{path}', 'name' => 'file' }])
  when 'resources/read'
    ok(id, 'contents' => [{ 'uri' => params['uri'], 'mimeType' => 'text/plain', 'text' => 'Read me.' }])
  when 'prompts/list'
    ok(id, 'prompts' => [{ 'name' => 'review', 'description' => 'Reviews code',
                           'arguments' => [{ 'name' => 'code', 'required' => true }] }])
  when 'prompts/get'
    ok(id, 'description' => 'A review',
           'messages' => [{ 'role' => 'user',
                            'content' => { 'type' => 'text',
                                           'text' => "Review: #{params.dig('arguments', 'code')}" } }])
  else error(id, -32_601, "method not found: #{method}")
  end
end

warn 'fake server: started'
$stdin.each_line do |line|
  message = JSON.parse(line)
  next unless message['method'] && message.key?('id')

  answer(message['id'], message['method'], message['params'] || {})
end
