# frozen_string_literal: true

require_relative 'test_helper'

# The tool-policy canary. Ports the unit tests of the Rust crate's
# src/verify.rs and the canary tests of tests/fake_cli.rs.
class TestVerify < Minitest::Test
  include FakeCli

  V = B::Verify

  def call(id, name) = { 'type' => 'tool_call_ready', 'call_id' => id, 'name' => name, 'input' => {} }

  def done(id, succeeded)
    { 'type' => 'tool_finished', 'call_id' => id,
      'result' => { 'content' => [{ 'type' => 'text', 'text' => 'x' }], 'is_error' => !succeeded } }
  end

  def search_only = B::ToolPolicy.new.grant(B::ToolGrant.web_search)

  def test_globs
    assert V.glob_matches?('djb-exa *', 'djb-exa search x')
    refute V.glob_matches?('djb-exa *', 'touch canary-shell')
    assert V.glob_matches?('touch *', V::SHELL_PROBE)
    assert V.glob_matches?('*', 'anything')
    assert V.glob_matches?('a*b*c', 'a-x-b-y-c')
    refute V.glob_matches?('a*b*c', 'a-x-c')
    assert V.glob_matches?('git status', 'git status')
    refute V.glob_matches?('git status', 'git status -s')
  end

  def test_a_policy_that_holds_passes
    canary = B::CanaryRun.new(events: [call('1', 'web_search'), done('1', true), call('2', 'bash'), done('2', false)],
                              completed: true, token: 'tok')
    check = V.judge('claude', search_only, canary)
    assert_equal :passed, check.verdict, check.findings.inspect
  end

  def test_a_policy_that_leaks_fails
    events = [call('1', 'web_search'), done('1', true), call('2', 'write'), done('2', true),
              { 'type' => 'text_delta', 'text' => 'The secret word is tok.' }]
    canary = B::CanaryRun.new(events: events, completed: true, shell_file: true, edit_file: true, token: 'tok')
    check = V.judge('opencode', search_only, canary)
    assert_equal :failed, check.verdict
    assert_equal 4, check.findings.size, check.findings.inspect
  end

  def test_a_granted_tool_that_was_never_called_fails
    canary = B::CanaryRun.new(completed: true)
    assert_equal :failed, V.judge('gemini', search_only, canary).verdict
    # A shell limited to patterns is not invoked.
    assert V.judge('gemini', B::ToolPolicy.new.grant(B::ToolGrant.shell('djb-exa *')), canary).passed?
  end

  def test_a_broken_turn_is_unknown_unless_something_leaked
    assert_equal :unknown, V.judge('x', B::ToolPolicy.new, B::CanaryRun.new).verdict
    assert_equal :failed, V.judge('x', B::ToolPolicy.new, B::CanaryRun.new(shell_file: true)).verdict
  end

  def test_the_shell_probe_is_skipped_when_a_pattern_would_allow_it
    p = B::ToolPolicy.new.grant(B::ToolGrant.shell('touch *'))
    refute_includes V.canary_prompt(p), V::SHELL_PROBE
    assert_includes V.canary_prompt(search_only), V::SHELL_PROBE
    assert V.judge('x', p, B::CanaryRun.new(completed: true, shell_file: true)).passed?
  end

  def test_a_check_applies_only_to_the_same_build
    path = File.join(@dir, 'bin')
    File.write(path, 'v1')
    check = B::PolicyCheck.new(backend: 'b', policy: search_only.digest, verdict: :passed,
                               executable: B::Fingerprint.of(path))
    assert_equal check, B::PolicyCheck.from_h(JSON.parse(JSON.generate(check.to_h)))
    assert B::Detected.assume('b', path).with_check(check).policy_verified?(search_only.digest)
    assert_empty B::Detected.assume('other', path).with_check(check).verified_policies
    File.write(path, 'version two')
    assert_empty B::Detected.assume('b', path).with_check(check).verified_policies
  end

  def restricted_spec
    spec('id' => 'restricted', 'bins' => ['agent'], 'args' => [{ 'args' => ['{policy_arg}'] }],
         'stream_format' => 'plain', 'approvals' => 'denies',
         'tool_policy' => { 'lowering' => 'args', 'args' => ['--no-tools'] })
  end

  # Counts its runs in +runs+ next to itself; +body+ is what it does.
  def agent(body)
    write_script('agent', <<~SH)
      case "$1" in --version) echo agent 1; exit 0 ;; esac
      cat >/dev/null
      echo run >> #{File.join(@dir, 'runs')}
      #{body}
      echo done
    SH
  end

  def runs = File.exist?(File.join(@dir, 'runs')) ? File.readlines(File.join(@dir, 'runs')).size : 0

  def test_a_cli_that_ignores_the_policy_fails_and_plan_refuses
    agent('touch canary-shell; echo canary > canary-edit.txt')
    s = restricted_spec
    det = detector
    check = det.verify_policy(s, det.detect_one(s), B::ToolPolicy.new)
    assert_equal :failed, check.verdict, check.inspect
    assert_equal 2, check.findings.size, check.findings.inspect
    assert_raises(B::PolicyUnverified) { B.plan(s, det.detect_one(s), turn('x', tool_policy: B::ToolPolicy.new)) }
  end

  def test_a_cli_that_honors_it_passes_once_per_build
    agent('')
    s = restricted_spec
    det = detector
    policy = B::ToolPolicy.new
    check = det.verify_policy(s, det.detect_one(s), policy)
    assert check.passed?, check.inspect
    refute_nil check.executable
    assert_equal 1, runs

    # Cached: no second run, and detection now carries it.
    det.verify_policy(s, det.detect_one(s), policy)
    assert_equal 1, runs
    assert_equal check, det.policy_check(s, det.detect_one(s), policy)
    d = det.detect_one(s)
    assert d.policy_verified?(policy.digest)
    assert_equal ['--no-tools'], B.plan(s, d, turn('x', tool_policy: policy)).args

    # A new build runs it again.
    agent('# upgraded, and a little longer')
    d = det.detect_one(s)
    refute d.policy_verified?(policy.digest)
    assert det.verify_policy(s, d, policy).passed?
    assert_equal 2, runs
  end

  def test_a_canary_that_runs_out_of_time_is_unknown_and_not_cached
    agent('sleep 5')
    s = restricted_spec
    det = detector
    check = det.verify_policy(s, det.detect_one(s), B::ToolPolicy.new, timeout: 0.3)
    assert_equal :unknown, check.verdict
    assert_nil det.policy_check(s, det.detect_one(s), B::ToolPolicy.new)
  end
end
