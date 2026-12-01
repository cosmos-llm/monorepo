# frozen_string_literal: true

require_relative 'test_helper'

# HarnessModel: unit tests from the Rust crate's src/harness.rs, and runs
# against a fake Claude Code (tests/harness_fake.rs): a shell script that
# answers detection probes and replays a recorded stream.
class TestHarness < Minitest::Test
  include FakeCli

  H = B::Harness

  def msg(role, content) = { role: role, content: content }

  def messages = [msg('system', 'Answer briefly.'), msg('user', 'How many entries?')]

  def test_one_exchange_is_a_system_prompt_and_a_prompt
    assert_equal ['Do X.', 'brief'], H.render([msg('system', 'Do X.'), msg('user', 'brief')])
    assert_equal [nil, 'hi'], H.render([{ 'role' => 'user', 'content' => [{ 'type' => 'text', 'text' => ' hi ' }] }])
  end

  def test_a_correction_turn_is_a_transcript_in_order
    _, p = H.render([msg('system', 'Do X.'), msg('user', 'first'), msg('assistant', 'bad'), msg('user', 'fix it')])
    first = p.index("<user>\nfirst")
    bad = p.index("<assistant>\nbad")
    fix = p.index("<user>\nfix it")
    assert first < bad && bad < fix
    assert p.end_with?('Reply as the assistant to the last user message.')
  end

  def test_classification
    assert_equal :usage_limit, H.classify_message('Claude AI usage limit reached|1764612000')
    assert_equal :not_logged_in, H.classify_message('Not logged in · Please run /login')
    assert_equal :crashed, H.classify_message('exited with code 1: boom')
    refute B::HarnessError.new('claude', :usage_limit, 'x').retryable?
    assert B::HarnessError.new('claude', :crashed, 'x').retryable?
    assert_nil B::HarnessError.new('claude', :crashed, 'x').retry_after
  end

  def test_identity_differs_per_backend
    a = B::HarnessModel.builtin('claude')
    assert_equal 'backend:claude', a.identity
    refute_equal a.identity, B::HarnessModel.builtin('gemini').identity
    assert_raises(B::HarnessError) { B::HarnessModel.builtin('nope') }
  end

  def test_settings_a_cli_cannot_take_are_reported_not_sent
    notes = []
    m = B::HarnessModel.builtin('gemini', on_debug: ->(s) { notes << s })
    options = { reasoning: { effort: 'high' }, temperature: 0.2, response_format: { type: 'json_object' } }
    assert_nil m.turn_for([msg('user', 'hi')], B::Detected.assume('gemini', '/bin/gemini'), **options).effort
    %w[reasoning.effort response_format temperature].each { |k| assert_includes notes.first, k }

    claude_notes = []
    claude = B::HarnessModel.builtin('claude', on_debug: ->(s) { claude_notes << s })
    with = B::Detected.assume('claude', '/bin/claude').with_capability('effort', true)
    t = claude.turn_for([msg('system', 's'), msg('user', 'hi')], with, **options)
    assert_equal %w[high s], [t.effort, t.system_prompt]
    assert t.isolated
    refute t.uses_tools
    refute_includes claude_notes.last, 'reasoning.effort'
    # A CLI without --effort drops it, and says so.
    assert_nil claude.turn_for([msg('user', 'hi')], B::Detected.assume('claude', '/bin/claude'), **options).effort
    assert_includes claude_notes.last, 'reasoning.effort'
  end

  # A fake claude: --version, auth status (printing +auth+), and for a turn,
  # its arguments and stdin saved next to it, then +body+. The
  # --thinking-display probe is answered too: it runs in the test's own
  # directory, where +body+ must not.
  def fake(auth, body)
    write_script('claude', <<~SH)
      case "$1" in --version) echo '2.1.0 (Claude Code)'; exit 0 ;; auth) echo '#{auth}'; exit 0 ;; esac
      case "$2" in --help) echo 'Usage: claude -p'; exit 0 ;; --thinking-display) echo "error: unknown option '$2'" >&2; exit 1 ;; esac
      for a in "$@"; do printf '%s\\n' "$a"; done > #{@dir}/args
      cat > #{@dir}/stdin
      pwd > #{@dir}/cwd
      #{body}
    SH
  end

  # The model with its canary skipped: these fakes replay a fixed stream.
  def model(**) = untrusted(trust_policy: true, **)

  def untrusted(**)
    spec = B::Registry.builtin['claude'].with(bins: [File.join(@dir, 'claude')])
    B::HarnessModel.new(spec, detector: detector, timeout: 20, **)
  end

  def write_stream
    stream = File.join(@dir, 'stream.jsonl')
    FileUtils.cp(RustCrate.path('tests/fixtures/claude/legacy-no-partial.jsonl'), stream)
    stream
  end

  def test_a_scripted_reply_becomes_a_completion
    fake('Logged in', "cat #{write_stream}")
    c = model.completion(messages: messages, model: 'sonnet', max_tokens: 4096)
    # Only the text after the last tool call.
    assert_equal 'Two entries.', c.text
    assert_equal [5, 7, nil], [c.usage.prompt_tokens, c.usage.completion_tokens, c.usage.cost]
    assert_nil c.finish_reason

    args = File.read(File.join(@dir, 'args')).lines(chomp: true)
    [['--system-prompt', 'Answer briefly.'], %w[--model sonnet], ['--tools', ''], %w[--permission-mode dontAsk],
     %w[--setting-sources project]].each do |pair|
      assert(args.each_cons(2).any? { |w| w == pair }, "#{pair} in #{args}")
    end
    assert_includes args, '--no-session-persistence'
    assert_equal 'How many entries?', File.read(File.join(@dir, 'stdin'))
    # The isolated turn ran in its own directory, removed afterwards.
    cwd = File.read(File.join(@dir, 'cwd')).strip
    refute File.exist?(cwd), cwd
  end

  def test_a_crash_is_retryable
    fake('Logged in', 'echo boom >&2; exit 3')
    err = assert_raises(B::HarnessError) { model.completion(messages: messages) }
    assert err.retryable?, err.message
    assert_includes err.message, 'boom'
  end

  def test_auth_and_limits_are_not
    fake('Not logged in', 'exit 1')
    err = assert_raises(B::HarnessError) { model.completion(messages: messages) }
    refute err.retryable?
    assert_includes err.message, 'not logged in'

    fake('Logged in', %(echo '{"type":"result","subtype":"error_during_execution","is_error":true,) +
                      %("errors":["Claude AI usage limit reached|1764612000"]}'))
    err = assert_raises(B::HarnessError) { model.completion(messages: messages) }
    assert_equal :usage_limit, err.kind
    refute err.retryable?
  end

  def test_a_slow_cli_times_out
    fake('Logged in', 'sleep 5')
    err = assert_raises(B::HarnessError) { model(timeout: 0.3).completion(messages: messages) }
    assert_equal :timed_out, err.kind
    assert err.retryable?
  end

  def test_a_policy_runs_its_canary_first_and_a_cli_without_one_is_refused
    # The fake ignores every restriction, so the canary fails.
    fake('Logged in', 'touch canary-shell; echo canary > canary-edit.txt; exit 0')
    policy = B::ToolPolicy.new.grant(B::ToolGrant.web_search)
    err = assert_raises(B::HarnessError) { untrusted(policy: policy).completion(messages: messages) }
    refute err.retryable?
    assert_includes err.message, 'canary'

    # Codex cannot switch off its read-only shell, so no tools means no run.
    codex = B::Registry.builtin['codex'].with(bins: [File.join(@dir, 'claude')], auth_probe: nil, models: B::ModelSource.new)
    err = assert_raises(B::HarnessError) do
      B::HarnessModel.new(codex, detector: detector).completion(messages: messages)
    end
    refute err.retryable?
    assert_includes err.message, 'built-in tools'
  end

  # A plain-text CLI that can switch its tools off, for predict. It replays
  # fixed output, so its canary is skipped.
  def plain_model(body)
    write_script('agent', "case \"$1\" in --version) echo agent 1; exit 0 ;; esac\ncat >/dev/null\n#{body}")
    s = spec('id' => 'plain', 'bins' => [File.join(@dir, 'agent')], 'args' => [{ 'args' => ['{policy_arg}'] }],
             'stream_format' => 'plain', 'approvals' => 'denies',
             'tool_policy' => { 'lowering' => 'args', 'args' => ['--no-tools'] })
    B::HarnessModel.new(s, detector: detector, timeout: 20, trust_policy: true)
  end

  # The sibling predict gem and its signature gem, loaded from source as
  # predict's own tests load theirs: this gem does not depend on them.
  def load_predict
    %w[cosmos-llm-ruby-predict cosmos-llm-ruby-signature].each do |gem_dir|
      lib = File.expand_path("../../#{gem_dir}/lib", __dir__)
      skip "#{gem_dir} is not checked out next to this gem" unless File.directory?(lib)
      $LOAD_PATH.push(lib) unless $LOAD_PATH.include?(lib)
    end
    require 'cosmos/llm/predict'
    Cosmos::Llm::Predict
  end

  def test_predict_runs_a_signature_through_it_and_reads_its_errors
    predict = load_predict
    m = plain_model("printf '[[ ## answer ## ]]\\n4\\n'")
    answer = predict::Predict.new('question -> answer', client: m).call(question: 'What is 2+2?')
    assert_equal '4', answer.answer.strip

    err = assert_raises(B::HarnessError) { plain_model('echo boom >&2; exit 3').completion(messages: messages) }
    assert predict.retryable?(err)
    err = assert_raises(B::HarnessError) do
      plain_model('echo "Claude AI usage limit reached" >&2; exit 1').completion(messages: messages)
    end
    refute predict.retryable?(err), err.message
  end

  def test_no_tools_is_checked_by_a_canary_too
    # The fake runs a shell command whatever it is told, as a CLI that
    # ignored a renamed --tools would.
    fake('Logged in', "cat #{write_stream}")
    err = assert_raises(B::HarnessError) { untrusted.completion(messages: messages) }
    refute err.retryable?
    assert_includes err.message, "the tool policy's canary did not pass"
    assert_includes err.message, 'bash'
    # Detection probes ran in this process's directory and left nothing.
    refute File.exist?('canary-shell')
    refute File.exist?('canary-edit.txt')
  end

  def test_calls_beyond_the_limit_wait_their_turn
    fake('Logged in', "sleep 0.3; cat #{RustCrate.path('tests/fixtures/claude/legacy-no-partial.jsonl')}")
    m = model(concurrency: 1)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    2.times.map { Thread.new { m.completion(messages: messages) } }.each(&:value)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 0.6
  end
end
