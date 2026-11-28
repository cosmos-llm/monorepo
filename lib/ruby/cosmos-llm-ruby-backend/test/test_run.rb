# frozen_string_literal: true

require_relative 'test_helper'

# Runner.run end to end against fake CLIs that replay recorded streams.
# Ports the Rust crate's tests/run_fake.rs.
class TestRun < Minitest::Test
  include FakeCli

  def fixture(rel) = RustCrate.path("tests/fixtures/#{rel}")

  def reg = @reg ||= B::Registry.builtin

  def unattended = turn('do it', posture: :unattended)

  def run_backend(id, bin, turn = unattended, **)
    events = []
    outcome = B.run(reg[id], B::Detected.assume(id, bin), turn, events: events, **)
    [outcome, events]
  end

  def test_a_replayed_claude_stream_becomes_agent_events
    # Reads the prompt from stdin, then replays a recording.
    bin = write_script('claude', "cat > #{@dir}/prompt.txt\ncat #{fixture('claude/partial-tool-subagent.jsonl')}")
    outcome, events = run_backend('claude', bin)

    assert outcome.exit.success?
    assert outcome.completed? && !outcome.failed? && !outcome.interrupted?
    assert_equal 'sess-1', outcome.session_id
    assert_equal 'do it', File.read(File.join(@dir, 'prompt.txt'))
    assert_equal JSON.parse(File.read(fixture('claude/partial-tool-subagent.events.json'))), events
  end

  def test_a_crash_without_a_result_is_an_error_with_stderr
    bin = write_script('codex', <<~SH)
      echo '{"type":"thread.started","thread_id":"t1"}'
      echo '{"type":"turn.started"}'
      echo 'panicked at codex-core' >&2
      exit 3
    SH
    outcome, events = run_backend('codex', bin)
    assert_equal 3, outcome.exit.code
    assert outcome.failed? && !outcome.completed?
    assert_equal 't1', outcome.session_id
    assert_equal({ 'type' => 'error', 'message' => 'codex exited with code 3: panicked at codex-core',
                   'retryable' => false }, events.last)
  end

  def test_a_clean_exit_without_a_result_is_still_an_error
    bin = write_script('gemini', %(echo '{"type":"message","role":"assistant","content":"half"}'))
    outcome, events = run_backend('gemini', bin)
    assert outcome.failed?
    assert_equal 'error', events.last['type']
    assert_includes events.last['message'], 'before finishing'
  end

  def test_cancelling_kills_the_process_and_ends_the_turn_interrupted
    bin = write_script('opencode', <<~SH)
      echo '{"type":"step_start","sessionID":"ses_1","part":{}}'
      echo '{"type":"text","sessionID":"ses_1","part":{"text":"working"}}'
      exec sleep 30
    SH
    token = Cosmos::Llm::CancelToken.new
    events = []
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    outcome = B.run(reg['opencode'], B::Detected.assume('opencode', bin), unattended, cancel: token) do |e|
      token.cancel if e['type'] == 'text_delta'
      events << e
    end
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    assert outcome.interrupted?
    assert_equal 'ses_1', outcome.session_id
    assert_equal({ 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'interrupted' } }, events.last)
  end

  def test_raw_frames_only_when_asked
    bin = write_script('gemini', <<~SH)
      echo '{"type":"something_new","x":1}'
      echo '{"type":"result","status":"success"}'
    SH
    [false, true].each do |emit_raw|
      _, events = run_backend('gemini', bin, emit_raw: emit_raw)
      assert_equal(emit_raw ? 1 : 0, events.count { |e| e['type'] == 'raw' })
    end
  end

  def test_plain_text_keeps_its_formatting
    bin = write_script('plain', %(printf '  indented\\n\\nlast'))
    s = spec('id' => 'plain', 'bins' => ['plain'], 'args' => [], 'stream_format' => 'plain', 'approvals' => 'denies')
    events = []
    outcome = B.run(s, B::Detected.assume('plain', bin), turn('x', uses_tools: false)) { |e| events << e }
    assert outcome.completed? && !outcome.failed?
    assert_equal "  indented\n\nlast", events.select { |e| e['type'] == 'text_delta' }.map { _1['text'] }.join
    assert_equal({ 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'end_turn' } }, events.last)
  end

  def test_a_supervised_tool_turn_is_refused_before_anything_runs
    bin = write_script('codex', "touch #{@dir}/ran")
    assert_raises(B::PostureRefused) { B.run(reg['codex'], B::Detected.assume('codex', bin), turn) }
    refute File.exist?(File.join(@dir, 'ran'))
  end

  def test_a_protocol_server_that_exits_at_once_fails_the_run
    bin = write_script('codex', 'echo gone >&2; exit 0')
    events = []
    outcome = B.run(reg['codex-app-server'], B::Detected.assume('codex', bin), turn, events: events)
    assert outcome.failed?
    refute outcome.completed?
    error = events.find { |e| e['type'] == 'error' }
    assert_equal 'codex-app-server exited during initialize: gone', error['message']
  end
end
