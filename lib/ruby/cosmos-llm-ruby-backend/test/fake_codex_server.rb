# frozen_string_literal: true

# A scripted +codex app-server+ for the tests: speaks the app-server
# protocol on stdin/stdout following the scenario in FAKE_CODEX_SCENARIO. A
# port of the fake server in the Rust crate's tests/codex_app_fake.rs.
# Nothing calls a model.

require 'json'

$stdout.sync = true

# One scripted server.
class FakeCodexServer
  def initialize(scenario)
    @scenario = scenario
    @next_id = 0
  end

  def send_msg(value) = $stdout.puts(JSON.generate(value))

  def note(method, params) = send_msg('method' => method, 'params' => params)

  def say(text)
    note('item/agentMessage/delta', 'threadId' => 'thr-new', 'turnId' => 'turn-1', 'itemId' => 'msg', 'delta' => text)
  end

  def next_msg
    line = $stdin.gets
    line && JSON.parse(line)
  end

  # The next request (skipping notifications and responses).
  def request
    loop do
      m = next_msg or raise 'client went away'
      return m if m.key?('id') && m.key?('method')
    end
  end

  def expect(method)
    m = request
    raise "expected #{method}, got #{m}" unless m['method'] == method

    m
  end

  def ask(method, params)
    @next_id += 1
    id = 1000 + @next_id
    send_msg('id' => id, 'method' => method, 'params' => params)
    loop do
      m = next_msg or raise 'client went away'
      return m if m['id'] == id && !m.key?('method')
    end
  end

  def turn_completed(status)
    note('thread/tokenUsage/updated',
         'threadId' => 'thr-new', 'turnId' => 'turn-1',
         'tokenUsage' => { 'total' => { 'totalTokens' => 12, 'inputTokens' => 8, 'outputTokens' => 4,
                                        'cachedInputTokens' => 2, 'cacheWriteInputTokens' => 0,
                                        'reasoningOutputTokens' => 1 }, 'last' => {} })
    note('turn/completed', 'threadId' => 'thr-new', 'turn' => { 'id' => 'turn-1', 'status' => status, 'error' => nil })
  end

  def archived?(unarchives)
    case @scenario
    when 'archived', 'unarchive-slow' then true
    when 'archived-once' then unarchives.zero?
    when 'resume' then false
    end
  end

  # Handles requests until the thread is open; returns what thread/start
  # asked (or the early turn/start) and the counters.
  def open_thread
    unarchives = 0
    resumes = 0
    thread = 'thr-new'
    loop do
      m = request
      case m['method']
      when 'thread/resume'
        resumes += 1
        id = m['params']['threadId']
        archived = archived?(unarchives)
        if archived.nil?
          send_msg('id' => m['id'], 'error' => { 'code' => -32_600, 'message' => 'no rollout found' })
        elsif archived
          send_msg('id' => m['id'], 'error' => { 'code' => -32_600, 'message' =>
            "session #{id} is archived. Run `codex unarchive #{id}` to unarchive it first." })
        else
          thread = id
          send_msg('id' => m['id'], 'result' => { 'thread' => { 'id' => id } })
        end
      when 'thread/unarchive'
        unarchives += 1
        # Never answers when slow.
        send_msg('id' => m['id'], 'result' => {}) unless @scenario == 'unarchive-slow'
      when 'thread/start'
        p = m['params']
        patches = p.dig('config', 'features.apply_patch_streaming_events') == true
        send_msg('id' => m['id'], 'result' => { 'thread' => { 'id' => 'thr-new' } })
        note('thread/started', 'thread' => { 'id' => 'thr-new' })
        start = { 'policy' => p['approvalPolicy'], 'sandbox' => p['sandbox'], 'model' => p['model'],
                  'patches' => patches }
        return [start, nil, thread, resumes, unarchives]
      when 'turn/start' then return [{}, m, thread, resumes, unarchives]
      else raise "unexpected #{m['method']}"
      end
    end
  end

  def run
    init = expect('initialize')
    version = @scenario == 'old' ? '0.100.0' : '0.153.4'
    send_msg('id' => init['id'], 'result' => { 'userAgent' => "codex_cli_rs/#{version} (Linux) fake" })
    start, turn_start, thread, resumes, unarchives = open_thread
    turn_start ||= expect('turn/start')
    input = turn_start['params']['input']
    send_msg('id' => turn_start['id'], 'result' => { 'turn' => { 'id' => 'turn-1', 'status' => 'inProgress' } })
    note('turn/started', 'threadId' => thread, 'turn' => { 'id' => 'turn-1' })

    case @scenario
    when 'turn', 'deny' then approval_turn(input, start, thread)
    when 'cancel'
      say('working')
      m = expect('turn/interrupt')
      send_msg('id' => m['id'], 'result' => {})
      say(" interrupt=#{m['params']['threadId']}/#{m['params']['turnId']}")
      turn_completed('interrupted')
    when 'linger'
      say('done')
      turn_completed('completed')
      # Ignores stdin closing; only a signal ends it.
      sleep 30
    else
      say("thread=#{thread} resumes=#{resumes} unarchives=#{unarchives} " \
          "patches=#{JSON.generate(start['patches'])} prompt=#{input[0]['text']}")
      turn_completed('completed')
    end
    # Exit once the client closes stdin.
    nil while next_msg
  end

  def approval_turn(input, start, thread)
    say("prompt=#{input[0]['text']} policy=#{JSON.generate(start['policy'])} " \
        "sandbox=#{JSON.generate(start['sandbox'])} model=#{JSON.generate(start['model'])} " \
        "patches=#{start['patches']};")
    answer = ask('item/commandExecution/requestApproval',
                 'threadId' => thread, 'turnId' => 'turn-1', 'itemId' => 'cmd-1', 'command' => 'ls',
                 'cwd' => '/repo', 'reason' => 'list files')
    decision = answer['result']['decision']
    if decision == 'accept'
      note('item/started', 'item' => { 'type' => 'commandExecution', 'id' => 'cmd-1', 'command' => 'ls',
                                       'status' => 'inProgress' })
      note('item/commandExecution/outputDelta', 'itemId' => 'cmd-1', 'delta' => "a.rs\n")
      note('item/completed', 'item' => { 'type' => 'commandExecution', 'id' => 'cmd-1', 'command' => 'ls',
                                         'status' => 'completed', 'aggregatedOutput' => "a.rs\n", 'exitCode' => 0 })
    else
      note('item/completed', 'item' => { 'type' => 'commandExecution', 'id' => 'cmd-1', 'command' => 'ls',
                                         'status' => 'declined' })
    end
    # A request this client does not offer is refused.
    refused = ask('item/tool/requestUserInput', 'itemId' => 'q')
    say(" decision=#{decision} refused=#{refused['error']['code']}")
    turn_completed('completed')
  end
end

FakeCodexServer.new(ENV.fetch('FAKE_CODEX_SCENARIO')).run
