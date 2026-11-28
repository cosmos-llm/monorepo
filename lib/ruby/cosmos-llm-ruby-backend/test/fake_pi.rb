# frozen_string_literal: true

# A scripted +pi --mode rpc+ for the tests: reads commands on stdin and
# writes responses and events on stdout following the scenario in
# FAKE_PI_SCENARIO. A port of the fake pi in the Rust crate's
# tests/pi_rpc_fake.rs. Nothing calls a model.

require 'json'

$stdout.sync = true

# One scripted pi.
class FakePi
  USAGE = { 'input' => 9, 'output' => 3, 'cacheRead' => 1, 'cacheWrite' => 0, 'totalTokens' => 12,
            'cost' => { 'total' => 0.002 } }.freeze

  def initialize(scenario)
    @scenario = scenario
  end

  def send_msg(value) = $stdout.puts(JSON.generate(value))

  def ok(cmd, data)
    send_msg('id' => cmd['id'], 'type' => 'response', 'command' => cmd['type'], 'success' => true, 'data' => data)
  end

  def say(text)
    send_msg('type' => 'message_update',
             'assistantMessageEvent' => { 'type' => 'text_delta', 'contentIndex' => 0, 'delta' => text })
  end

  def end_turn(reason)
    send_msg('type' => 'turn_end', 'message' => { 'role' => 'assistant', 'usage' => USAGE, 'stopReason' => reason },
             'toolResults' => [])
  end

  def next_msg
    line = $stdin.gets
    line && JSON.parse(line)
  end

  def expect(kind)
    m = next_msg or raise 'host went away'
    raise "expected #{kind}, got #{m}" unless m['type'] == kind

    m
  end

  # Asks a dialog and returns the host's answer.
  def dialog(v)
    send_msg(v)
    m = expect('extension_ui_response')
    raise "answer for #{m['id']}, not #{v['id']}" unless m['id'] == v['id']

    m
  end

  def run
    session = '/s/new.jsonl'
    first = next_msg or raise 'no command'
    if first['type'] == 'switch_session'
      if @scenario == 'resume-fail'
        send_msg('id' => first['id'], 'type' => 'response', 'command' => 'switch_session', 'success' => false,
                 'error' => 'no such session')
      else
        session = first['sessionPath']
        ok(first, { 'cancelled' => false })
      end
      first = next_msg
    end
    raise "expected prompt, got #{first}" unless first['type'] == 'prompt'

    if @scenario == 'reject'
      send_msg('id' => first['id'], 'type' => 'response', 'command' => 'prompt', 'success' => false,
               'error' => 'model not found')
      nil while next_msg
      return
    end
    ok(first, { 'disposition' => 'started' })
    state = expect('get_state')
    ok(state, { 'sessionFile' => session, 'sessionId' => 'abc', 'isStreaming' => true })

    # Accepted is not finished: the run only starts now.
    sleep 0.1
    send_msg('type' => 'agent_start')
    send_msg('type' => 'turn_start')
    return unless played_to_end?(first)

    send_msg('type' => 'agent_end', 'messages' => [])
    send_msg('type' => 'agent_settled', 'aborted' => false)
    nil while next_msg
  end

  # Plays the scenario; false when it already ended the process's work.
  def played_to_end?(prompt)
    case @scenario
    when 'turn', 'resume', 'resume-fail' then tool_turn(prompt)
    when 'ui' then dialogs
    when 'cancel'
      say('working')
      ok(expect('clear_queue'), { 'steering' => [], 'followUp' => [] })
      abort = expect('abort')
      end_turn('aborted')
      send_msg('type' => 'agent_end', 'messages' => [])
      ok(abort, nil)
      nil while next_msg
      return false
    when 'steer'
      say('waiting')
      m = expect('steer')
      ok(m, { 'disposition' => 'queued' })
      say(" steered=#{m['message']}")
      end_turn('stop')
    when 'retry' then retried
    when 'linger', 'stubborn'
      say('done')
      end_turn('stop')
      send_msg('type' => 'agent_end', 'messages' => [])
      trap('TERM', 'IGNORE') if @scenario == 'stubborn'
      # pi stays up after agent_end and ignores stdin closing here.
      sleep 30
      return false
    else raise "unknown scenario #{@scenario}"
    end
    true
  end

  def tool_turn(prompt)
    images = Array(prompt['images'])
    say("prompt=#{prompt['message']} images=#{images.size} data=#{images.dig(0, 'data')};")
    call = { 'type' => 'toolCall', 'id' => 'c1', 'name' => 'read', 'arguments' => { 'path' => 'a.rs' } }
    send_msg('type' => 'message_update', 'assistantMessageEvent' => { 'type' => 'toolcall_start', 'contentIndex' => 1,
                                                                      'id' => 'c1', 'toolName' => 'read' })
    send_msg('type' => 'message_update', 'assistantMessageEvent' => { 'type' => 'toolcall_end', 'contentIndex' => 1,
                                                                      'toolCall' => call })
    end_turn('toolUse')
    send_msg('type' => 'tool_execution_start', 'toolCallId' => 'c1', 'toolName' => 'read',
             'args' => { 'path' => 'a.rs' })
    send_msg('type' => 'tool_execution_end', 'toolCallId' => 'c1', 'toolName' => 'read',
             'result' => { 'content' => [{ 'type' => 'text', 'text' => 'fn main() {}' }] }, 'isError' => false)
    send_msg('type' => 'turn_start')
    say('done')
    end_turn('stop')
  end

  def dialogs
    c = dialog('type' => 'extension_ui_request', 'id' => 'u1', 'method' => 'confirm', 'title' => 'Clear?',
               'message' => 'All lost.')
    send_msg('type' => 'extension_ui_request', 'id' => 'n1', 'method' => 'notify', 'message' => 'fyi')
    s = dialog('type' => 'extension_ui_request', 'id' => 'u2', 'method' => 'select', 'title' => 'Pick',
               'options' => %w[red blue])
    i = dialog('type' => 'extension_ui_request', 'id' => 'u3', 'method' => 'input', 'title' => 'Name?')
    say("confirm=#{JSON.generate(c)} select=#{JSON.generate(s)} input=#{JSON.generate(i)}")
    end_turn('stop')
  end

  def retried
    send_msg('type' => 'turn_end', 'message' => { 'role' => 'assistant', 'stopReason' => 'error',
                                                  'errorMessage' => '529 overloaded' })
    send_msg('type' => 'agent_end', 'willRetry' => true)
    send_msg('type' => 'auto_retry_start', 'attempt' => 1, 'maxAttempts' => 3, 'delayMs' => 10,
             'errorMessage' => '529 overloaded')
    send_msg('type' => 'turn_start')
    say('recovered')
    end_turn('stop')
    send_msg('type' => 'auto_retry_end', 'success' => true, 'attempt' => 1)
  end
end

FakePi.new(ENV.fetch('FAKE_PI_SCENARIO')).run
