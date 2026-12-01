# frozen_string_literal: true

require_relative 'test_helper'

# Planning is pure, so these tests build invocations without spawning.
class TestLaunch < Minitest::Test
  B = Cosmos::Llm::Backend
  P = B::Planner

  def reg = @reg ||= B::Registry.builtin
  def detected(id) = B::Detected.assume(id, "/bin/#{id}")
  def turn(prompt = 'hi', **) = B::Turn.new(prompt: prompt, cwd: '/w', **)

  def test_golden_turn_plans_to_the_golden_invocation
    t = B::Turn.from_h(RustCrate.json('tests/golden/turn.json'))
    d = B::Detected.from_h(RustCrate.json('tests/golden/detected.json'))
    assert_equal RustCrate.json('tests/golden/invocation.json'), P.plan(reg['claude'], d, t).to_h
  end

  def test_golden_files_round_trip
    { 'turn' => B::Turn, 'detected' => B::Detected, 'invocation' => B::Invocation }.each do |name, type|
      json = RustCrate.json("tests/golden/#{name}.json")
      assert_equal json, type.from_h(json).to_h, name
    end
    assert_equal :unattended, B::Turn.from_h(RustCrate.json('tests/golden/turn.json')).posture
    assert B::Detected.from_h(RustCrate.json('tests/golden/detected.json')).has?('partial_messages')
  end

  def test_claude_unattended_args
    d = detected('claude').with_capability('partial_messages', true)
    inv = P.plan(reg['claude'], d, turn('hello', model: 'sonnet', posture: :unattended))
    assert_equal %w[-p --output-format stream-json --verbose --include-partial-messages --model sonnet
                    --permission-mode bypassPermissions], inv.args
    assert_equal 'hello', inv.stdin
    assert_equal :stdin, inv.prompt_method
  end

  def test_the_default_model_is_not_passed
    inv = P.plan(reg['claude'], detected('claude'), turn(model: 'default', posture: :unattended))
    refute_includes inv.args, '--model'
  end

  def test_supervised_tool_turns_are_refused_without_routing
    err = assert_raises(B::PostureRefused) { P.plan(reg['codex'], detected('codex'), turn) }
    assert_includes err.message, 'cannot route tool approvals back'
    ok = P.plan(reg['codex'], detected('codex'), turn(uses_tools: false))
    refute_includes ok.args, '--dangerously-bypass-approvals-and-sandbox'
  end

  def test_supervised_refuses_a_backend_that_may_act_without_asking
    [true, false].each do |uses_tools|
      assert_raises(B::PostureRefused) { P.plan(reg['pi'], detected('pi'), turn(uses_tools: uses_tools)) }
    end
  end

  def test_a_routed_backend_is_fine_supervised_and_carries_a_protocol_turn
    inv = P.plan(reg['codex-app-server'], detected('codex'), turn('go', model: 'gpt-5', images: ['a.png']))
    assert_equal :protocol, inv.prompt_method
    assert_equal ['app-server'], inv.args
    assert_nil inv.stdin
    assert_equal({ 'prompt' => 'go', 'model' => 'gpt-5', 'images' => ['a.png'], 'posture' => 'supervised' },
                 inv.protocol.to_h)
  end

  def test_codex_resume_puts_the_id_after_the_flags
    t = turn('next', posture: :unattended, resume_session_id: 'thr_1', extra_dirs: %w[/a /b], images: ['/i.png'])
    inv = P.plan(reg['codex'], detected('codex').with_capability('add_dir', true), t)
    assert_equal %w[exec resume --json --skip-git-repo-check --add-dir /a --add-dir /b --image /i.png
                    --dangerously-bypass-approvals-and-sandbox thr_1], inv.args
    assert inv.resuming
  end

  def test_images_need_an_image_rule
    assert_raises(B::ImagesUnsupported) do
      P.plan(reg['claude'], detected('claude'), turn('x', posture: :unattended, images: ['/a.png']))
    end
  end

  def research
    B::ToolPolicy.new.grant(B::ToolGrant.web_search).grant(B::ToolGrant.web_fetch)
                 .grant(B::ToolGrant.shell('djb-exa *'))
  end

  def crm = B::Mcp::ToolBundle.new.server(B::Mcp::McpServerSpec.stdio('crm', '/bin/crm'))

  def trusting(spec, detected, turn, **) = P.plan(spec, detected, turn, allow_unverified_policy: true, **)

  def test_a_policy_lets_a_supervised_tool_turn_through
    t = turn('research', tool_policy: research)
    inv = trusting(reg['claude'], detected('claude'), t)
    assert_equal ['--tools', 'WebSearch,WebFetch,Bash', '--allowedTools', 'WebSearch,WebFetch,Bash(djb-exa *)',
                  '--permission-mode', 'dontAsk'], inv.args.last(6)
    refute_includes inv.args, 'bypassPermissions'
    assert_equal research.digest, inv.policy
    # Without a policy the same turn is still refused.
    assert_raises(B::PostureRefused) { trusting(reg['claude'], detected('claude'), turn('x')) }
    # A policy never rides along with the don't-ask flags.
    err = assert_raises(B::PolicyRefused) { trusting(reg['claude'], detected('claude'), t.with(posture: :unattended)) }
    assert_equal :invalid, err.error.kind
    # A spec without a tool_policy block cannot take one.
    err = assert_raises(B::PolicyRefused) { trusting(reg['pi'], detected('pi'), t) }
    assert_equal :unsupported, err.error.kind
  end

  def test_a_policy_needs_a_passed_canary
    t = turn('research', tool_policy: research)
    err = assert_raises(B::PolicyUnverified) { P.plan(reg['claude'], detected('claude'), t) }
    assert_equal ['claude', research.digest], [err.backend, err.digest]
    P.plan(reg['claude'], detected('claude').with_verified_policy(research), t)
    # An inexpressible grant is reported first, verified or not.
    assert_raises(B::PolicyRefused) { P.plan(reg['codex'], detected('codex'), turn('x', tool_policy: research)) }
  end

  def test_codex_refuses_a_shell_pattern_naming_it
    p = B::ToolPolicy.new.grant(B::ToolGrant.read).grant(B::ToolGrant.shell('djb-exa *'))
    err = assert_raises(B::PolicyRefused) { trusting(reg['codex'], detected('codex'), turn('x', tool_policy: p)) }
    assert_includes err.message, 'djb-exa *'
  end

  def test_opencode_takes_a_policy_in_its_config_env
    t = turn('x', tool_policy: B::ToolPolicy.new.grant(B::ToolGrant.web_fetch), tools: crm)
    inv = trusting(reg['opencode'], detected('opencode'), t)
    cfg = JSON.parse(inv.env[B::Mcp::OPENCODE_CONFIG_ENV])
    # The MCP lowering and the policy share the one variable.
    assert_equal 'local', cfg['mcp']['crm']['type']
    assert_equal %w[allow deny], cfg['permission'].values_at('webfetch', 'bash')
    assert_equal false, cfg['tools']['read']
    # Without a policy a tool turn is refused, as for any `denies` CLI.
    assert_raises(B::PostureRefused) { trusting(reg['opencode'], detected('opencode'), turn('x')) }
  end

  def test_a_turn_without_tools_loses_the_builtins_where_the_cli_can_say_so
    t = turn('x', uses_tools: false)
    inv = P.plan(reg['claude'], detected('claude'), t)
    assert(inv.args.each_cons(2).any? { |pair| pair == ['--tools', ''] })
    assert_equal B::ToolPolicy.new.digest, inv.policy
    inv = P.plan(reg['opencode'], detected('opencode'), t)
    assert_includes inv.env[B::Mcp::OPENCODE_CONFIG_ENV], '"bash":false'
    # Codex cannot drop its read-only shell: the turn runs as before.
    inv = P.plan(reg['codex'], detected('codex'), t)
    assert_nil inv.policy
    refute_includes inv.args, '--sandbox'
  end

  def test_gemini_writes_its_policy_beside_the_prompt_files
    inv = trusting(reg['gemini'], detected('gemini'), turn('x', tool_policy: research), prompt_dir: '/prompts')
    assert_equal 1, inv.scratch_files.size
    path = inv.scratch_files.first.path
    assert path.start_with?('/prompts/'), path
    assert_equal path, inv.args[inv.args.index('--policy') + 1]
    assert_equal inv.to_h, B::Invocation.from_h(inv.to_h).to_h
  end

  def test_isolated_turns_drop_the_users_setup
    t = B::Turn.new(prompt: 'x', cwd: '', isolated: true, uses_tools: false)
    claude = P.plan(reg['claude'], detected('claude'), t)
    %w[--setting-sources --no-session-persistence --strict-mcp-config].each do |flag|
      assert_includes claude.args, flag
    end
    assert claude.temp_cwd
    assert claude.cwd.start_with?(Dir.tmpdir), claude.cwd
    refute File.exist?(claude.cwd)
    codex = P.plan(reg['codex'], detected('codex'), t)
    assert_includes codex.args, '--ignore-user-config'
    assert_includes codex.args, '--ephemeral'
    # A caller's own directory is kept.
    kept = P.plan(reg['claude'], detected('claude'), t.with(cwd: '/w'))
    refute kept.temp_cwd
    assert_equal '/w', kept.cwd
    # A bundle keeps its servers reachable: the rule needs no_tool_bundle.
    inv = P.plan(reg['claude'], detected('claude'), t.with(tools: crm), claude_mcp: :mcp_json)
    refute_includes inv.args, '--strict-mcp-config'
    # Isolated and resuming contradict each other.
    assert_raises(B::InvalidTurn) { P.plan(reg['claude'], detected('claude'), t.with(resume_session_id: 's')) }
  end

  def test_system_prompt_and_effort
    t = turn('task', uses_tools: false, system_prompt: 'be brief', effort: 'high')
    claude = P.plan(reg['claude'], detected('claude').with_capability('effort', true), t)
    assert(claude.args.each_cons(2).any? { |pair| pair == ['--system-prompt', 'be brief'] })
    assert(claude.args.each_cons(2).any? { |pair| pair == %w[--effort high] })
    assert_equal 'task', claude.stdin
    # Gemini has no system-prompt flag: it goes at the top.
    assert_equal "be brief\n\ntask", P.plan(reg['gemini'], detected('gemini'), t).stdin
    assert_includes P.plan(reg['codex'], detected('codex'), t).args, 'model_reasoning_effort="high"'
    assert_raises(B::InvalidTurn) { P.plan(reg['codex'], detected('codex'), t.with(effort: 'high" x="1')) }
  end

  def test_new_turn_fields_round_trip
    t = turn('x', tool_policy: research, isolated: true, system_prompt: 's', effort: 'low')
    assert_equal t, B::Turn.from_h(JSON.parse(JSON.generate(t.to_h)))
    d = detected('claude').with_verified_policy(research).with_verified_policy(research)
    assert_equal [research.digest], d.verified_policies
    assert_equal d, B::Detected.from_h(d.to_h)
  end

  def test_unavailable_backends_are_refused
    assert_raises(B::BackendUnavailable) { P.plan(reg['gemini'], B::Detected.unavailable('gemini'), turn) }
  end

  def test_substitution_is_one_pass
    assert_equal 'use {model}', P.substitute('{prompt}') { |n| n == 'prompt' ? 'use {model}' : nil }
    assert_equal '--x=1{', P.substitute('--x={a}{') { '1' }
    assert_equal '{a{b}', P.substitute('{a{b}') { |n| n == 'b' ? 'B' : nil }
  end

  def test_windows_quoting_lengths
    assert_equal 3, P.windows_quoted_len('abc')
    assert_equal 2, P.windows_quoted_len('')
    assert_equal 5, P.windows_quoted_len('a b')
    assert_equal 6, P.windows_quoted_len('a"b')
    assert_equal 7, P.windows_quoted_len('a b\\')
  end

  def test_command_line_limits
    assert P.fits_command_line?('/bin/x', ['a' * 1000], windows: false)
    refute P.fits_command_line?('/bin/x', ['a' * (128 * 1024)], windows: false)
    refute P.fits_command_line?('C:/x.cmd', ['a' * 9000], windows: true)
    assert P.fits_command_line?('C:/x.exe', ['a' * 9000], windows: true)
  end

  def test_stream_json_stdin
    line = P.stream_json_user_message('hi')
    assert line.end_with?("\n")
    message = { 'role' => 'user', 'content' => [{ 'type' => 'text', 'text' => 'hi' }] }
    assert_equal({ 'type' => 'user', 'message' => message },
                 JSON.parse(line))
  end
end
