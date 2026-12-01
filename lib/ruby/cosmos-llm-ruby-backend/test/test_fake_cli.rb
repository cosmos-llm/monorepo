# frozen_string_literal: true

require_relative 'test_helper'

# Detection, probing and launching against fake CLIs. Ports the Rust
# crate's tests/fake_cli.rs.
class TestFakeCli < Minitest::Test
  include FakeCli

  # A CLI with --version, auth status, --help, a hidden --secret flag, and
  # models.
  FAKE = <<~SH
    case "$1" in
      --version) echo "fake-agent 1.2.3"; echo "build abc" ;;
      auth) echo "Logged in as someone"; exit 0 ;;
      --help) echo "Usage: fake [options]"; echo "  --add-dir <dir>   more dirs"; echo "  --model <m>" ;;
      --secret) echo "error: option '--secret <mode>' argument '$2' is invalid" >&2; exit 1 ;;
      --nope) echo "error: unknown option '--nope'" >&2; exit 1 ;;
      models) printf 'prov/alpha  (default)\\nprov/beta\\n' ;;
      *) echo "unexpected: $*" >&2; exit 64 ;;
    esac
  SH

  # Prints its argument count, then echoes stdin.
  ECHO = 'echo "argc=$#"; cat'

  def fake_spec(id = 'fake')
    spec('id' => id, 'bins' => ['fake-agent'],
         'auth_probe' => { 'args' => %w[auth status], 'missing_patterns' => ['not logged in'] },
         'models' => { 'type' => 'command', 'args' => ['models'], 'format' => 'lines',
                       'fallback' => [{ 'id' => 'x' }] },
         'capabilities_probe' => [
           { 'capability' => 'add_dir', 'flag' => '--add-dir', 'method' => 'help' },
           { 'capability' => 'resume', 'flag' => '--resume', 'method' => 'help' },
           { 'capability' => 'secret', 'flag' => '--secret', 'method' => 'reject_check' },
           { 'capability' => 'nope', 'flag' => '--nope', 'method' => 'reject_check' }
         ],
         'args' => [{ 'args' => ['--json'] },
                    { 'args' => ['--resume', '{resume_id}'],
                      'when' => [{ 'type' => 'capability', 'name' => 'resume' }] }],
         'stream_format' => 'plain', 'approvals' => 'denies')
  end

  def echo_spec(methods)
    spec('id' => 'echo', 'bins' => ['echo-agent'],
         'args' => [{ 'args' => ['--print'] }, { 'args' => ['{prompt}'] }, { 'args' => ['--file', '{prompt_file}'] }],
         'prompt_delivery' => { 'methods' => methods }, 'stream_format' => 'plain', 'approvals' => 'denies')
  end

  def test_probes_version_auth_capabilities_and_models
    bin = write_script('fake-agent', FAKE)
    d = detector.detect_one(fake_spec)

    assert d.available, d.inspect
    assert_equal bin, d.path
    assert_equal 'fake-agent 1.2.3', d.version
    assert_equal :ok, d.auth
    # --help lists --add-dir but not --resume.
    assert d.has?('add_dir')
    refute d.has?('resume')
    assert_equal false, d.capabilities['resume']
    # The hidden flag rejects the value, not the option.
    assert d.has?('secret')
    refute d.has?('nope')
    assert_equal :live, d.models_source
    assert_equal %w[prov/alpha prov/beta], d.models.map(&:id)
    assert_empty d.diagnostics
  end

  def test_a_fake_cli_whose_help_lacks_resume_keeps_the_flag_out
    write_script('fake-agent', FAKE)
    s = fake_spec
    d = detector.detect_one(s)
    inv = B.plan(s, d, turn(uses_tools: false, resume_session_id: 'sess-1'))
    assert_equal ['--json'], inv.args
  end

  def test_one_hanging_backend_does_not_hold_up_the_others
    write_script('fake-agent', FAKE)
    write_script('hangs', 'exec sleep 30')
    hanging = spec('id' => 'hangs', 'bins' => ['hangs'], 'args' => [], 'stream_format' => 'plain')
    missing = spec('id' => 'missing', 'bins' => ['not-installed-anywhere'], 'args' => [], 'stream_format' => 'plain')

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    found = detector(probe_timeout: 0.3).detect([hanging, fake_spec, missing])
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 5

    assert_equal %w[hangs fake missing], found.map(&:id)
    refute found[0].available
    assert_equal :probe_timed_out, found[0].diagnostics[0].code
    assert found[1].available
    refute found[2].available
    assert_equal :not_found, found[2].diagnostics[0].code
  end

  def test_a_hanging_capability_probe_leaves_only_that_capability_off
    write_script('fake-agent', 'case "$1" in --version) echo 1.0 ;; --slow) exec sleep 30 ;; *) exit 1 ;; esac')
    s = spec('id' => 'slowcap', 'bins' => ['fake-agent'], 'args' => [], 'stream_format' => 'plain',
             'capabilities_probe' => [{ 'capability' => 'slow', 'flag' => '--slow', 'method' => 'reject_check' }])
    d = detector(probe_timeout: 0.3).detect_one(s)
    assert d.available
    refute d.has?('slow')
    assert_equal :probe_timed_out, d.diagnostics[0].code
  end

  def test_failures_are_reported_not_raised
    write_script('fake-agent',
                 'case "$1" in --version) echo 2.0 ;; auth) echo "Not logged in" ;; models) exit 3 ;; esac')
    d = detector.detect_one(fake_spec)
    assert d.available
    assert_equal :missing, d.auth
    assert_equal :fallback, d.models_source
    assert_equal 'x', d.models[0].id
    codes = d.diagnostics.map(&:code)
    assert_includes codes, :auth_missing
    assert_includes codes, :models_fallback
  end

  def test_a_failing_version_probe_makes_the_backend_unavailable
    write_script('fake-agent', 'echo broken >&2; exit 2')
    d = detector.detect_one(fake_spec)
    refute d.available
    assert_equal :probe_failed, d.diagnostics[0].code
    assert_includes d.diagnostics[0].message, 'broken'
  end

  def test_results_are_cached_until_the_executable_changes
    counter = File.join(@dir, 'count')
    body = "echo x >> \"#{counter}\"; case \"$1\" in --version) echo 1.0 ;; esac"
    bin = write_script('fake-agent', body)
    s = spec('id' => 'c', 'bins' => ['fake-agent'], 'args' => [], 'stream_format' => 'plain')
    det = detector
    runs = -> { File.readlines(counter).size }

    2.times { det.detect_one(s) }
    assert_equal 1, runs.call

    # Reinstalling changes the size, which invalidates the entry.
    File.write(bin, "#!/bin/sh\n#{body}\n# v2\n")
    det.detect_one(s)
    assert_equal 2, runs.call

    det.clear
    det.detect_one(s)
    assert_equal 3, runs.call
  end

  def test_a_200kb_prompt_goes_by_stdin_even_when_arguments_are_preferred
    write_script('echo-agent', ECHO)
    s = echo_spec(%w[arg stdin])
    d = detector.detect_one(s)
    assert d.available

    small = B.plan(s, d, turn('short prompt', uses_tools: false))
    assert_equal :arg, small.prompt_method
    assert_equal ['--print', 'short prompt'], small.args
    assert_nil small.stdin

    prompt = "0123456789abcdef\n" * ((200 * 1024 / 17) + 1)
    assert_operator prompt.bytesize, :>, 200 * 1024
    inv = B.plan(s, d, turn(prompt, uses_tools: false))
    assert_equal :stdin, inv.prompt_method
    assert_equal ['--print'], inv.args

    process = B.spawn(inv)
    out = process.read_to_end
    exit_info = process.wait
    assert exit_info.success?, exit_info.inspect
    assert_equal "argc=1\n#{prompt}", out
  end

  def test_a_prompt_too_large_for_every_method_is_refused
    s = echo_spec(%w[arg])
    d = B::Detected.assume('echo', File.join(@dir, 'echo-agent'))
    assert_raises(B::PromptTooLarge) { B.plan(s, d, turn('x' * 300 * 1024, uses_tools: false)) }
  end

  def test_a_prompt_file_is_written_and_removed
    write_script('echo-agent', 'cat "$3"')
    s = echo_spec(%w[file])
    d = B::Detected.assume('echo', File.join(@dir, 'echo-agent'))
    t = turn('from a file', uses_tools: false)
    inv = B.plan(s, d, t, prompt_dir: @dir)
    file = inv.prompt_file.path
    assert_equal %w[--print --file], inv.args[0, 2]

    process = B.spawn(inv)
    assert File.exist?(file)
    out = process.read_to_end
    process.wait
    assert_equal 'from a file', out
    refute File.exist?(file)

    assert_raises(B::NoPromptDir) { B.plan(s, d, t) }
  end

  def test_supervised_refuses_a_backend_whose_only_mode_is_yolo
    write_script('yolo-agent', 'echo "$@"')
    s = spec('id' => 'yolo', 'bins' => ['yolo-agent'],
             'args' => [{ 'args' => ['--yolo'], 'when' => [{ 'type' => 'unattended' }] }, { 'args' => ['{prompt}'] }],
             'prompt_delivery' => { 'methods' => ['arg'] }, 'stream_format' => 'plain', 'approvals' => 'none')
    assert_equal ['--yolo'], s.headless_args
    d = detector.detect_one(s)

    # Refused even for a turn that promises no tools.
    [true, false].each do |uses_tools|
      assert_raises(B::PostureRefused) { B.plan(s, d, turn(uses_tools: uses_tools)) }
    end

    inv = B.plan(s, d, turn(posture: :unattended))
    assert_equal %w[--yolo hi], inv.args
    process = B.spawn(inv)
    assert_equal "--yolo hi\n", process.read_to_end
    assert process.wait.success?
  end

  def test_spawn_reports_exit_code_and_stderr
    write_script('echo-agent', 'echo oops >&2; exit 7')
    s = echo_spec(%w[stdin])
    d = B::Detected.assume('echo', File.join(@dir, 'echo-agent'))
    process = B.spawn(B.plan(s, d, turn('x', uses_tools: false)))
    process.read_to_end
    exit_info = process.wait
    assert_equal 7, exit_info.code
    assert_equal "oops\n", exit_info.stderr_tail
  end

  def test_a_missing_executable_raises_a_spawn_error
    s = echo_spec(%w[stdin])
    d = B::Detected.assume('echo', File.join(@dir, 'not-there'))
    assert_raises(B::SpawnError) { B.spawn(B.plan(s, d, turn('x', uses_tools: false))) }
  end

  def test_the_builtin_specs_detect_against_fake_executables
    %w[claude codex gemini].each do |bin|
      write_script(bin, 'case "$1" in --version) echo "9.9.9" ;; *) exit 1 ;; esac')
    end
    found = detector.detect(B::Registry.builtin.specs).to_h { |d| [d.id, d] }
    assert found['claude'].available
    assert_equal '9.9.9', found['codex'].version
    assert_equal :missing, found['codex'].auth
    refute found['opencode'].available
    refute found['claude'].has?('thinking_display')
  end

  def test_an_isolated_turn_runs_in_an_empty_directory_that_is_removed
    # Prints its working directory and what is in it.
    write_script('echo-agent', 'pwd; ls -A; echo end')
    d = B::Detected.assume('echo', File.join(@dir, 'echo-agent'))
    inv = B.plan(echo_spec(%w[stdin]), d, B::Turn.new(prompt: 'hi', cwd: '', uses_tools: false, isolated: true))
    assert inv.temp_cwd
    refute File.exist?(inv.cwd)

    process = B.spawn(inv)
    lines = process.read_to_end.lines(chomp: true)
    assert process.wait.success?
    assert_equal File.basename(inv.cwd), File.basename(lines[0])
    assert_equal 'end', lines[1], "the directory was not empty: #{lines}"
    refute File.exist?(inv.cwd), "the run's directory was left behind"
  end

  def test_a_policy_file_exists_only_while_the_run_does
    # Prints the file named after --policy.
    write_script('gem', 'while [ $# -gt 0 ]; do [ "$1" = "--policy" ] && cat "$2"; shift; done')
    s = spec('id' => 'gem', 'bins' => ['gem'], 'args' => [{ 'args' => ['{policy_arg}'] }], 'stream_format' => 'plain',
             'approvals' => 'denies',
             'tool_policy' => { 'lowering' => 'gemini_policy_file',
                                'grants' => { 'web_search' => ['google_web_search'] } })
    d = B::Detected.assume('gem', File.join(@dir, 'gem'))
    policy = B::ToolPolicy.new.grant(B::ToolGrant.web_search)
    t = turn('hi', tool_policy: policy)
    assert_raises(B::PolicyUnverified) { B.plan(s, d, t, prompt_dir: @dir) }
    inv = B.plan(s, d.with_verified_policy(policy), t, prompt_dir: @dir)
    file = inv.scratch_files.first.path
    process = B.spawn(inv)
    out = process.read_to_end
    process.wait
    assert_includes out, 'toolName = ["google_web_search"]'
    refute File.exist?(file)
  end

  def test_a_scratch_file_that_exists_already_is_refused
    write_script('echo-agent', 'cat')
    planted = File.join(@dir, 'planted')
    File.write(planted, 'mine')
    inv = B.plan(echo_spec(%w[stdin]), B::Detected.assume('echo', File.join(@dir, 'echo-agent')),
                 turn('x', uses_tools: false))
    inv = inv.with(scratch_files: [B::PromptFile.new(path: planted, contents: 'theirs')])
    assert_raises(B::SpawnError) { B.spawn(inv) }
    assert_equal 'mine', File.read(planted)
  end
end
