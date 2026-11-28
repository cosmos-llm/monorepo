# frozen_string_literal: true

# A scripted ACP agent for the tests: speaks JSON-RPC on stdin/stdout
# following the scenario in FAKE_ACP_SCENARIO. A port of the fake agent in
# the Rust crate's tests/acp_fake.rs. Nothing calls a model.

require 'json'

$stdout.sync = true

# One scripted agent.
class FakeAcpAgent
  OPTIONS = [{ 'optionId' => 'once', 'name' => 'Allow', 'kind' => 'allow_once' },
             { 'optionId' => 'always', 'name' => 'Always', 'kind' => 'allow_always' },
             { 'optionId' => 'reject', 'name' => 'Reject', 'kind' => 'reject_once' }].freeze
  ENDED = { 'stopReason' => 'end_turn' }.freeze

  def initialize(scenario)
    @scenario = scenario
    @model = nil
  end

  def send_msg(value) = $stdout.puts(JSON.generate(value))

  def respond(id, result) = send_msg('jsonrpc' => '2.0', 'id' => id, 'result' => result)

  def fail_with(id, code, message)
    send_msg('jsonrpc' => '2.0', 'id' => id, 'error' => { 'code' => code, 'message' => message })
  end

  def update(update)
    send_msg('jsonrpc' => '2.0', 'method' => 'session/update',
             'params' => { 'sessionId' => 's', 'update' => update })
  end

  def say(text) = update('sessionUpdate' => 'agent_message_chunk', 'content' => { 'type' => 'text', 'text' => text })

  def next_msg
    line = $stdin.gets
    line && JSON.parse(line)
  end

  # Reads until the response to our request +id+.
  def answer(id)
    loop do
      m = next_msg or raise 'client went away'
      return m if m['id'] == id && !m.key?('method')
    end
  end

  def await_cancel
    while (m = next_msg)
      return if m['method'] == 'session/cancel'
    end
  end

  def ask(id, call, options)
    send_msg('jsonrpc' => '2.0', 'id' => id, 'method' => 'session/request_permission',
             'params' => { 'sessionId' => 's', 'toolCall' => { 'toolCallId' => call }, 'options' => options })
    answer(id)['result']['outcome']
  end

  def run
    while (msg = next_msg)
      id = msg['id']
      case msg['method']
      when 'initialize'
        respond(id, 'protocolVersion' => 1, 'agentCapabilities' => { 'loadSession' => @scenario != 'noload' },
                    'authMethods' => [])
      when 'session/new' then respond(id, 'sessionId' => 'new-1')
      when 'session/load'
        if @scenario == 'loadfail'
          fail_with(id, -32_002, 'Resource not found: session old-9')
        else
          say('OLD HISTORY')
          respond(id, nil)
        end
      when 'session/set_config_option'
        next fail_with(id, -32_601, 'Method not found') if @scenario == 'set_model'

        @model = msg.dig('params', 'value')
        respond(id, {})
      when 'session/set_model'
        @model = msg.dig('params', 'modelId')
        respond(id, {})
      when 'session/prompt' then prompt(id, msg['params'])
      end
    end
  end

  def prompt(id, params)
    case @scenario
    when 'permission', 'permission_twice' then permissions(id, @scenario == 'permission' ? %w[t1] : %w[t1 t2])
    when 'noopt'
      update('sessionUpdate' => 'tool_call', 'toolCallId' => 't1', 'kind' => 'edit', 'status' => 'pending')
      outcome = ask(900, 't1', [{ 'optionId' => 'always', 'name' => 'Always', 'kind' => 'allow_always' }])
      raise "expected cancelled, got #{outcome}" unless outcome['outcome'] == 'cancelled'

      await_cancel
      respond(id, 'stopReason' => 'cancelled')
    when 'unclosed'
      update('sessionUpdate' => 'tool_call', 'toolCallId' => 't1', 'kind' => 'read', 'status' => 'in_progress',
             'rawInput' => { 'path' => '/etc/hosts' })
      say('read it')
      respond(id, ENDED)
    when 'silent'
      sleep 3
      respond(id, ENDED)
    when 'slow'
      4.times do
        sleep 0.3
        say('.')
      end
      respond(id, ENDED)
    when 'cancel'
      say('working')
      await_cancel
      respond(id, 'stopReason' => 'cancelled')
    when 'fs'
      send_msg('jsonrpc' => '2.0', 'id' => 77, 'method' => 'fs/read_text_file',
               'params' => { 'sessionId' => 's', 'path' => '/etc/hosts' })
      say("fs error #{answer(77)['error']['code']}")
      respond(id, ENDED)
    when 'overloaded' then fail_with(id, -32_603, 'Overloaded')
    when 'steer' then steer(id)
    when 'crash'
      warn 'boom: out of cheese'
      exit 3
    else echo(id, params)
    end
  end

  def permissions(id, calls)
    chosen = calls.each_with_index.map do |call, n|
      update('sessionUpdate' => 'tool_call', 'toolCallId' => call, 'title' => 'List files', 'kind' => 'execute',
             'status' => 'pending', 'rawInput' => { 'command' => 'ls' })
      outcome = ask(900 + n, call, OPTIONS)
      if outcome['outcome'] == 'cancelled'
        await_cancel
        return respond(id, 'stopReason' => 'cancelled')
      end
      picked = outcome['optionId']
      if picked == 'reject'
        update('sessionUpdate' => 'tool_call_update', 'toolCallId' => call, 'status' => 'failed')
      else
        update('sessionUpdate' => 'tool_call_update', 'toolCallId' => call, 'status' => 'in_progress')
        update('sessionUpdate' => 'tool_call_update', 'toolCallId' => call, 'status' => 'completed',
               'content' => [{ 'type' => 'content', 'content' => { 'type' => 'text', 'text' => 'a.txt' } }])
      end
      picked
    end
    say("chose #{chosen.join(',')}")
    respond(id, ENDED)
  end

  def steer(id)
    say('waiting')
    loop do
      m = next_msg or raise 'client went away'
      next unless m['method'] == 'session/steer'
      raise "steered the wrong session: #{m}" unless m.dig('params', 'sessionId') == 'new-1'

      say(" steered: #{m.dig('params', 'prompt', 0, 'text')}")
      respond(m['id'], {})
      break
    end
    respond(id, ENDED)
  end

  def echo(id, params)
    blocks = params['prompt']
    image = blocks.find { |b| b['type'] == 'resource_link' }&.fetch('uri') || 'none'
    say("prompt=#{blocks[0]['text']} model=#{@model || 'default'} session=#{params['sessionId']} image=#{image}")
    respond(id, 'stopReason' => 'end_turn', 'usage' => { 'inputTokens' => 5, 'outputTokens' => 2, 'totalTokens' => 7 })
  end
end

FakeAcpAgent.new(ENV.fetch('FAKE_ACP_SCENARIO')).run
