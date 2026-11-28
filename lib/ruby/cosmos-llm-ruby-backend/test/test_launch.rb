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
      assert_raises(B::PostureRefused) { P.plan(reg['opencode'], detected('opencode'), turn(uses_tools: uses_tools)) }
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
