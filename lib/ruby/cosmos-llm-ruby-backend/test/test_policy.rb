# frozen_string_literal: true

require_relative 'test_helper'

# Tool policies and their lowerings. Ports the unit tests of the Rust
# crate's src/policy.rs and its golden test (tests/golden.rs).
class TestPolicy < Minitest::Test
  B = Cosmos::Llm::Backend
  G = B::ToolGrant
  SCRATCH = '/tmp/cosmos-policy.toml'

  def spec(id) = B::Registry.builtin[id].tool_policy

  def research
    B::ToolPolicy.new.grant(G.web_fetch).grant(G.web_search).grant(G.shell('djb-exa *'))
                 .grant(G.shell('djb-outscraper *'))
  end

  def lowered(id, policy, bundle = B::Mcp::ToolBundle.new) = B::Policy.lower(policy, spec(id), bundle, SCRATCH)

  def crm = B::Mcp::ToolBundle.new.server(B::Mcp::McpServerSpec.stdio('crm', '/bin/crm'))

  def test_the_golden_policy_round_trips_and_has_the_rust_digest
    json = RustCrate.json('tests/golden/tool_policy.json')
    policy = B::ToolPolicy.from_h(json)
    assert_equal json, policy.to_h
    assert_equal ['djb-exa *', 'djb-outscraper *'], policy.shell_patterns
    # Computed by the Rust crate's ToolPolicy::digest.
    assert_equal 'sha256:cdaf7ec76dff8c9354f3655a6c226861e64296c6b34fd3115db9bd694d91d049', policy.digest
    assert_equal 'sha256:e4418b3dd90bcd0ca108fc6d09d0c06164fecb4c18f5080a698e7a95bb8cc67d', B::ToolPolicy.new.digest
  end

  def test_the_digest_sorts_like_the_rust_enum
    # Variant order, then a pattern-less shell first, then by pattern; any
    # shell swallows the patterned grants. Digests computed by the Rust crate.
    wide = B::ToolPolicy.new.grant(G.shell("b\té/\"x")).grant(G.any_shell).grant(G.edit).grant(G.read)
                        .grant(G.shell('a *'))
    assert_equal '{"allow":[{"tool":"read"},{"tool":"edit"},{"tool":"shell"}],"deny_rest":true}',
                 JSON.generate(wide.normalized.to_h)
    assert_equal 'sha256:02b9c27a791558cb514c9523ef471518860d6d76a845cc648ea393288b7c29dc', wide.digest
    patterned = B::ToolPolicy.new.grant(G.shell("b\té/\"x")).grant(G.shell('a *')).grant(G.edit).grant(G.web_fetch)
    assert_equal 'sha256:f9df409d01112b1496858a7948adf725d8c1a306a8143d0d6657f0ec1a24bc0b', patterned.digest
  end

  def test_digest_ignores_order_and_repeats
    b = research.with(allow: research.allow.reverse + [G.web_search])
    assert_equal research.digest, b.digest
    refute_equal research.digest, B::ToolPolicy.new.digest
    wide = research.grant(G.any_shell)
    assert_nil wide.normalized.shell_patterns
    assert wide.normalized.any_shell?
  end

  def test_grants_read_and_write_the_serde_shape
    assert_equal G.shell('djb-exa *'), G.from_h('tool' => 'shell', 'pattern' => 'djb-exa *')
    assert_equal({ 'tool' => 'web_fetch' }, G.web_fetch.to_h)
    assert_raises(ArgumentError) { G.from_h('tool' => 'web_fetch', 'pattern' => 'x') }
    assert_raises(ArgumentError) { G.from_h('tool' => 'browser') }
    assert B::ToolPolicy.from_h({}).deny_rest
  end

  def test_claude_offers_and_preapproves_the_grants
    assert_equal ['--tools', 'WebSearch,WebFetch,Bash', '--allowedTools',
                  'WebSearch,WebFetch,Bash(djb-exa *),Bash(djb-outscraper *)', '--permission-mode', 'dontAsk'],
                 lowered('claude', research).args
    assert_equal ['--tools', '', '--permission-mode', 'dontAsk'], lowered('claude', B::ToolPolicy.new).args
    # Servers handed over on purpose are pre-approved.
    assert_equal ['--allowedTools', 'mcp__crm'], lowered('claude', B::ToolPolicy.new, crm).args[2, 2]
    err = assert_raises(B::PolicyError) { lowered('claude', B::ToolPolicy.new.grant(G.shell('a, b'))) }
    assert_equal :grant, err.kind
  end

  def test_codex_refuses_patterns_and_needs_read
    err = assert_raises(B::PolicyError) { lowered('codex', research) }
    assert_equal [:always, 'read'], [err.kind, err.grant]
    err = assert_raises(B::PolicyError) { lowered('codex', research.grant(G.read)) }
    assert_includes err.grant, 'web_fetch'
    ok = lowered('codex', B::ToolPolicy.new.grant(G.read).grant(G.web_search))
    assert_equal ['--search', '--sandbox', 'read-only', '-c', 'approval_policy="never"'], ok.args
    err = assert_raises(B::PolicyError) { lowered('codex', B::ToolPolicy.new.grant(G.read).grant(G.shell('git *'))) }
    assert_includes err.grant, 'git *'
  end

  def test_opencode_names_every_tool_and_never_asks
    l = lowered('opencode', B::ToolPolicy.new.grant(G.web_fetch).grant(G.shell('djb-exa *')))
    assert_empty l.args
    cfg = l.env_json[B::Mcp::OPENCODE_CONFIG_ENV]
    assert_equal [true, true, false, false], cfg['tools'].values_at('webfetch', 'bash', 'write', 'task')
    assert_equal({ 'edit' => 'deny', 'webfetch' => 'allow', 'bash' => { '*' => 'deny', 'djb-exa *' => 'allow' } },
                 cfg['permission'])
    # OpenCode 1.2.16 has no web-search tool.
    assert_raises(B::PolicyError) { lowered('opencode', research) }
  end

  def test_gemini_writes_a_policy_file
    l = lowered('gemini', B::ToolPolicy.new.grant(G.web_search).grant(G.shell('djb-exa *')), crm)
    assert_equal ['--policy', SCRATCH], l.args
    toml = l.files.first.contents
    assert_includes toml, "toolName = \"*\"\ndecision = \"deny\"\npriority = 998"
    assert_includes toml, "toolName = \"run_shell_command\"\ncommandPrefix = [\"djb-exa\"]\ndecision = \"allow\""
    assert_includes toml, 'toolName = ["google_web_search"]'
    assert_includes toml, "mcpName = \"crm\"\ntoolName = \"*\"\ndecision = \"allow\""
    # Only prefixes.
    assert_raises(B::PolicyError) { lowered('gemini', B::ToolPolicy.new.grant(G.shell('git * --dry-run'))) }
  end

  def test_env_json_merges_with_what_is_there
    env = { 'K' => '{"mcp": {"a": 1}, "tools": {"x": true}}' }
    out = B::Policy.merge_env_json(env, 'K', { 'tools' => { 'y' => false }, 'permission' => { 'edit' => 'deny' } })
    want = { 'mcp' => { 'a' => 1 }, 'tools' => { 'x' => true, 'y' => false }, 'permission' => { 'edit' => 'deny' } }
    assert_equal want, JSON.parse(out['K'])
    assert_equal({ 'a' => 1 }, JSON.parse(B::Policy.merge_env_json({ 'K' => 'nope' }, 'K', { 'a' => 1 })['K']))
  end

  def test_only_allowlists
    err = assert_raises(B::PolicyError) { lowered('claude', B::ToolPolicy.new(deny_rest: false)) }
    assert_equal :invalid, err.kind
    assert_raises(B::PolicyError) { lowered('claude', B::ToolPolicy.new.grant(G.shell("a\nb"))) }
    assert_raises(B::PolicyError) { lowered('claude', B::ToolPolicy.new.grant(G.shell('  '))) }
  end

  # tests/golden.rs: one policy, rendered for every backend that can take
  # it. Codex needs read granted and cannot limit shell, and OpenCode has no
  # web search, so each gets the nearest policy it can express exactly.
  def test_the_golden_lowerings
    golden_policy = B::ToolPolicy.from_h(RustCrate.json('tests/golden/tool_policy.json'))
    lower = ->(id, p) { B::Policy.lower(p, spec(id), B::Mcp::ToolBundle.new, '/scratch/policy.toml') }
    no_search = golden_policy.with(allow: golden_policy.allow.reject { |g| g == G.web_search })
    computed = {
      'claude' => lower.call('claude', golden_policy),
      'codex' => lower.call('codex', B::ToolPolicy.new.grant(G.read).grant(G.web_search)),
      'gemini' => lower.call('gemini', golden_policy),
      'opencode' => lower.call('opencode', no_search)
    }
    assert_raises(B::PolicyError) { lower.call('codex', golden_policy) }
    assert_raises(B::PolicyError) { lower.call('opencode', golden_policy) }
    golden = RustCrate.json('tests/golden/policy_lowerings.json')
    assert_equal golden, computed.transform_values(&:to_h)
    golden.each { |id, h| assert_equal h, B::PolicyLowered.from_h(h).to_h, id }
  end

  def test_the_builtin_specs_validate_and_round_trip_their_policy_blocks
    data = RustCrate.json('data/backends.json')
    data['backends'].each do |h|
      s = B::BackendSpec.from_h(h)
      assert_empty s.validate, s.id
      h['tool_policy'] ? assert_equal(h['tool_policy'], s.tool_policy.to_h, s.id) : assert_nil(s.tool_policy, s.id)
    end
  end

  def test_spec_validation_of_policy_blocks
    base = { 'id' => 'x', 'bins' => ['x'], 'args' => [{ 'args' => ['{prompt}'] }],
             'prompt_delivery' => { 'methods' => ['arg'] }, 'stream_format' => 'plain' }
    no_arg = B::BackendSpec.from_h(base.merge('tool_policy' => { 'lowering' => 'args' }))
    assert_includes no_arg.validate, 'tool_policy renders arguments but no rule uses {policy_arg}'
    stray = B::BackendSpec.from_h(base.merge('args' => base['args'] + [{ 'args' => ['{policy_arg}'] }]))
    assert_includes stray.validate, 'a rule uses {policy_arg} but there is no tool_policy'
    oc = B::BackendSpec.from_h(base.merge('tool_policy' => { 'lowering' => 'opencode_config',
                                                             'grants' => { 'shell' => ['bash'], 'fly' => [] },
                                                             'always' => ['shell'] }))
    problems = oc.validate
    assert_includes problems, 'tool_policy.grants: unknown kind "fly"'
    assert_includes problems, 'tool_policy: shell is in both always and grants'
    assert_includes problems, 'tool_policy.grants.shell: "bash" is not in native_tools'
    assert_includes problems, 'tool_policy: opencode_config needs native_tools'
  end
end
