# frozen_string_literal: true

require_relative 'test_helper'

# The resume guard, the reseed prompt, rejection detection, and
# Resume.run against fake CLIs. Ports the Rust crate's resume.rs unit tests
# and the resume module of tests/fake_cli.rs.
class TestResume < Minitest::Test
  include FakeCli

  M = Cosmos::Llm::Message
  R = Cosmos::Llm::Backend::Resume

  def stored(**)
    B::ResumeRecord.new(backend: 'claude', session_id: 's1', cwd: '/w', model: 'sonnet', last_message_id: 4,
                        stable_prompt_hash: 'aa', **)
  end

  def now(**)
    B::ResumeState.new(backend: 'claude', cwd: '/w', model: 'sonnet', last_message_id: 4, stable_prompt_hash: 'aa',
                       **)
  end

  def test_golden_files_round_trip
    rec = RustCrate.json('tests/golden/resume_record.json')
    assert_equal rec, B::ResumeRecord.from_h(rec).to_h
    assert_equal 12, B::ResumeRecord.from_h(rec).last_message_id
    report = RustCrate.json('tests/golden/resume_report.json')
    assert_equal report, B::ResumeReport.from_h(report).to_h
    assert_equal B::RejectionSignal.structured, B::ResumeReport.from_h(report).rejection
    verdicts = RustCrate.json('tests/golden/resume_verdicts.json')
    parsed = verdicts.map { |v| B::ResumeVerdict.from_h(v) }
    assert_equal verdicts, parsed.map(&:to_h)
    assert parsed[0].resume?
    assert_equal [:resume_rejected], parsed[2].reasons
  end

  def test_a_matching_record_resumes_without_the_stable_prefix
    v = B::ResumeGuard.evaluate(stored, now)
    assert v.resume?
    refute B::ResumeGuard.include_stable?(stored, now, v)
    assert B::ResumeGuard.include_stable?(stored, now(stable_prompt_hash: 'bb'), v)
  end

  def test_every_failed_check_is_reported
    s = B::ResumeState.new(backend: 'codex', cwd: '/elsewhere', last_message_id: 9)
    assert_equal %i[backend_changed model_changed cwd_changed conversation_advanced],
                 B::ResumeGuard.evaluate(stored, s).reasons
    assert_equal [:missing_cursor], B::ResumeGuard.evaluate(stored(last_message_id: nil), now).reasons
    assert_equal [:no_record], B::ResumeGuard.evaluate(nil, now).reasons
  end

  def test_default_model_spellings_are_the_same_model
    assert B::ResumeGuard.evaluate(stored(model: 'default'), now(model: nil)).resume?
    assert B::ResumeGuard.evaluate(stored(model: ''), now(model: nil)).resume?
  end

  def test_a_fresh_prompt_carries_the_stable_prefix_and_transcript
    c = B::Conversation.new(transcript: [M.user('rename foo'), M.assistant('Done.'), M.user('keep going'),
                                         M.assistant('All renamed.')],
                            stable_prefix: 'You are careful.', stable_prompt_hash: 'aa')
    p = R.reseed_prompt(c, 'now run the tests', stable: true, transcript: true)
    assert p.stable_sent && p.transcript_sent && !p.continuation_expanded
    assert p.text.start_with?("You are careful.\n\n")
    assert_includes p.text, "<message role=\"user\">\nrename foo\n</message>"
    assert p.text.end_with?("</transcript>\n\nnow run the tests")
    # No "## user" lines: the output-integrity role guard reads them as a
    # fabricated turn.
    refute_match(/^##\s*user/i, p.text)

    # A directive expands to the last real request, not the last directive.
    p = R.reseed_prompt(c, 'Continue.', stable: false, transcript: true)
    assert p.continuation_expanded && !p.stable_sent
    assert p.text.end_with?("\n\nrename foo")

    # Resuming: just the new message.
    assert_equal 'continue', R.reseed_prompt(c, 'continue', stable: false, transcript: false).text
  end

  def test_tool_calls_and_results_are_summarized_and_reasoning_left_out
    blocks = Cosmos::Llm::Block
    text = R.render_transcript([
                                 M.new(role: :assistant, content: [blocks::Thinking.new(text: 'secret plan'),
                                                                   blocks::ToolUse.new(id: 't1', name: 'bash',
                                                                                       input: { 'z' => 1, 'a' => 2 })]),
                                 M.tool_result('t1', 'ok', is_error: true),
                                 M.user('')
                               ])
    assert_equal "<transcript>\n<message role=\"assistant\">\n[tool call bash: {\"a\":2,\"z\":1}]\n</message>\n" \
                 "<message role=\"tool\">\n[tool error: ok]\n</message>\n</transcript>", text
  end

  def test_continuation_directives
    assert R.continuation?('  Keep going! ')
    assert R.continuation?('PROCEED...')
    refute R.continuation?('continue with the parser, then add tests')
    assert_nil R.last_real_request([M.user('continue'), M.tool_result('t', 'x')])
  end

  def test_handle_digests_are_stable_and_hide_the_id
    assert_equal R.handle_digest('abc'), R.handle_digest('abc')
    refute_equal R.handle_digest('abc'), R.handle_digest('abd')
    assert_equal 'sha256:ba7816bf8f01cfea', R.handle_digest('abc')
    assert_equal 'sha256:'.size + 16, stored.handle_digest.size
  end

  def test_text_fallback_needs_an_attempt_and_no_output
    codex = B::Registry.builtin['codex']
    outcome = B::RunOutcome.new(exit: B::ExitInfo.new(code: 1, stderr_tail: ''), session_id: nil, completed: false,
                                failed: true, interrupted: false)
    err = { 'type' => 'error', 'message' => 'codex exited with code 1: Error: No rollout found for thread ID t1',
            'retryable' => false }
    assert_equal B::RejectionSignal.text('no rollout found for thread id'),
                 B::ResumeFailure.detect(codex, true, outcome, [err])
    assert_nil B::ResumeFailure.detect(codex, false, outcome, [err])
    assert_nil B::ResumeFailure.detect(codex, true, outcome, [{ 'type' => 'text_delta', 'text' => 'hm' }, err])
    assert_equal B::RejectionSignal.structured,
                 B::ResumeFailure.detect(codex, true, outcome.with(resume_rejected: true), [])
  end

  # -- against a fake Claude Code

  # Each call appends its arguments to +calls+ and its stdin to +prompts+.
  # A --resume is rejected the way Claude rejects an unknown session (an
  # error result with no turns and no API time) unless ACCEPT is in the
  # directory; with REJECT_ALL every call is. Otherwise it says SAY (or
  # "ok") as session fresh-1.
  def fake_claude
    d = @dir
    write_script('claude', <<~SH)
      echo "$*" >> #{d}/calls
      cat >> #{d}/prompts; echo '<<END>>' >> #{d}/prompts
      reject='{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"duration_ms":4,"duration_api_ms":0,"errors":["No conversation found with session ID: s-old"]}'
      if [ -e #{d}/REJECT_ALL ]; then echo "$reject"; exit 1; fi
      case " $* " in
        *" --resume "*) if [ ! -e #{d}/ACCEPT ]; then echo "$reject"; exit 1; fi ;;
      esac
      say=ok; [ -e #{d}/SAY ] && say=$(cat #{d}/SAY)
      echo '{"type":"system","subtype":"init","session_id":"fresh-1"}'
      printf '{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"%s"}],"stop_reason":"end_turn"}}\\n' "$say"
      echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"duration_api_ms":900,"usage":{"input_tokens":40,"output_tokens":3}}'
    SH
  end

  def conversation
    B::Conversation.new(transcript: [M.user('port the lexer to Rust'), M.assistant('Half of it is done.')],
                        last_message_id: 2, stable_prefix: 'Be terse.', stable_prompt_hash: 'h1')
  end

  def claude_turn(prompt, **) = turn(prompt, model: 'sonnet', posture: :unattended, **)

  def record_in
    B::ResumeRecord.new(backend: 'claude', session_id: 's-old', cwd: @dir, model: 'sonnet', last_message_id: 2,
                        stable_prompt_hash: 'h1')
  end

  def go(turn, record)
    events = []
    ran = B.run_resumable(B::Registry.builtin['claude'], B::Detected.assume('claude', fake_claude), turn,
                          conversation, record, events: events)
    [ran, events]
  end

  def calls = File.readlines(File.join(@dir, 'calls'), chomp: true)

  def prompts = File.read(File.join(@dir, 'prompts')).split("<<END>>\n").reject(&:empty?)

  def touch(name, body = '') = File.write(File.join(@dir, name), body)

  def reseeded?(events) = events.any? { |e| e['type'] == 'session_reseeded' }

  def test_a_matching_record_resumes_with_only_the_new_message
    touch('ACCEPT')
    rec = record_in
    ran, events = go(claude_turn('now add tests'), rec)
    assert ran.report.verdict.resume?
    assert ran.report.attempted && !ran.report.auto_reseeded
    refute ran.report.transcript_sent || ran.report.stable_sent
    assert_equal rec.handle_digest, ran.report.handle
    assert_equal 1, calls.size
    assert_includes calls[0], '--resume s-old'
    assert_equal ['now add tests'], prompts
    refute reseeded?(events)
    assert_equal 'fresh-1', ran.record.session_id
    assert_equal 40, ran.record.last_input_tokens
    assert_nil ran.record.last_message_id
  end

  def test_a_changed_model_starts_fresh_with_the_full_transcript
    touch('ACCEPT')
    ran, events = go(claude_turn('now add tests', model: 'opus'), record_in)
    assert_equal B::ResumeVerdict.fresh(:model_changed), ran.report.verdict
    assert !ran.report.attempted && ran.report.auto_reseeded
    assert ran.report.transcript_sent && ran.report.stable_sent
    refute_includes calls[0], '--resume'
    sent = prompts[0]
    assert sent.start_with?("Be terse.\n\n"), sent
    assert_includes sent, 'port the lexer to Rust'
    assert_includes sent, 'Half of it is done.'
    assert sent.end_with?('now add tests')
    assert_equal({ 'type' => 'session_reseeded', 'backend' => 'claude', 'reasons' => ['model_changed'] }, events[0])
    assert_equal 'opus', ran.record.model
  end

  def test_a_rejected_resume_is_reseeded_once_and_its_events_dropped
    ran, events = go(claude_turn('continue'), record_in)
    assert_equal B::RejectionSignal.structured, ran.report.rejection
    assert ran.report.attempted && ran.report.auto_reseeded
    assert ran.report.continuation_expanded
    assert_equal 2, ran.report.runs
    assert_equal 2, calls.size
    assert_includes calls[0], '--resume s-old'
    refute_includes calls[1], '--resume'
    # The directive became the last real request, after the transcript.
    assert_equal 'continue', prompts[0]
    assert_includes prompts[1], '<transcript>'
    assert prompts[1].end_with?('port the lexer to Rust'), prompts[1]
    # The rejected attempt's error never reached the caller.
    refute(events.any? { |e| e['type'] == 'error' })
    assert_equal({ 'type' => 'session_reseeded', 'backend' => 'claude', 'reasons' => ['resume_rejected'] }, events[0])
    assert ran.outcome.completed? && !ran.outcome.failed?
    assert_equal 'fresh-1', ran.record.session_id
  end

  def test_a_reseed_that_fails_too_is_not_retried_again
    touch('REJECT_ALL')
    ran, events = go(claude_turn('go'), record_in)
    assert_equal 2, calls.size
    assert_equal 2, ran.report.runs
    assert ran.outcome.failed?
    # The second failure is the caller's to see.
    assert(events.any? { |e| e['type'] == 'error' })
    assert_nil ran.record
  end

  def test_session_not_found_in_a_turns_text_is_not_a_rejection
    touch('SAY', 'No conversation found with session ID: s-old')
    # No record: nothing to resume, so nothing can be rejected.
    ran, events = go(claude_turn('what does it say'), nil)
    assert_equal [:no_record], ran.report.verdict.reasons
    refute ran.report.auto_reseeded
    assert_nil ran.report.rejection
    assert_equal 1, calls.size
    refute reseeded?(events)

    # Nor in a resumed turn's text: the model ran.
    touch('ACCEPT')
    ran, = go(claude_turn('again'), record_in)
    assert ran.report.attempted
    assert_nil ran.report.rejection
    assert_equal 2, calls.size
  end

  def test_codex_is_caught_by_its_error_text
    d = @dir
    bin = write_script('codex', <<~SH)
      echo "$*" >> #{d}/calls
      cat > /dev/null
      case " $* " in
        *" resume "*) echo 'Error: No rollout found for thread id thr_9' >&2; exit 1 ;;
      esac
      echo '{"type":"thread.started","thread_id":"thr_new"}'
      echo '{"type":"turn.started"}'
      echo '{"type":"item.completed","item":{"id":"i1","type":"agent_message","text":"done"}}'
      echo '{"type":"turn.completed","usage":{"input_tokens":3,"output_tokens":1}}'
    SH
    rec = B::ResumeRecord.new(backend: 'codex', session_id: 'thr_9', cwd: @dir, last_message_id: 2)
    ran = B.run_resumable(B::Registry.builtin['codex'], B::Detected.assume('codex', bin),
                          turn('next', posture: :unattended), conversation, rec)
    assert_equal B::RejectionSignal.text('no rollout found for thread id'), ran.report.rejection
    assert_equal 2, calls.size
    assert_equal 'thr_new', ran.record.session_id
  end

  def test_a_backend_without_sessions_always_starts_fresh
    bin = write_script('plain', 'cat')
    s = spec('id' => 'plain', 'bins' => ['plain'], 'args' => [], 'stream_format' => 'plain', 'approvals' => 'denies')
    rec = B::ResumeRecord.new(backend: 'plain', session_id: 'p', cwd: @dir, last_message_id: 2)
    events = []
    ran = B.run_resumable(s, B::Detected.assume('plain', bin), turn('hi', uses_tools: false), conversation, rec,
                          events: events)
    assert_equal [:unsupported], ran.report.verdict.reasons
    refute ran.report.auto_reseeded || ran.report.attempted
    assert ran.report.transcript_sent
    assert_includes events.select { |e| e['type'] == 'text_delta' }.map { |e| e['text'] }.join, '<transcript>'
    assert_nil ran.record
  end
end
