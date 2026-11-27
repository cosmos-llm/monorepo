# frozen_string_literal: true

require_relative 'test_helper'

class TestPayload < Minitest::Test
  Observe = Cosmos::Llm::Observe
  PayloadPolicy = Observe::PayloadPolicy

  def r
    Observe::Redactor.builtin
  end

  def test_unknown_mcp_tool_input_is_replaced
    value, counts = PayloadPolicy.builtin.redact_value(
      r, 'mcp__acme__lookup_customer', :input, { 'customer_id' => 'c_123', 'note' => 'VIP' }
    )
    assert_equal '[REDACTED:tool_input:mcp]', value
    assert_equal({ 'tool_input' => 1 }, counts)
  end

  def test_unknown_names_never_leak
    assert_equal '[REDACTED:tool_output:unknown_tool]',
                 Observe.tool_placeholder('/home/alice/secret-tool --token abc', :output)
    ['x', 'Bash', 'mcp__a__b', 'README', '', nil, :grep].each do |name|
      assert_includes Observe::TOOL_FAMILIES, Observe.tool_family(name)
    end
    policy = PayloadPolicy.builtin
    assert_equal 'bash', policy.safe_tool_name('bash')
    assert_equal 'mcp', policy.safe_tool_name('mcp__corp__hr')
  end

  def test_tool_families
    assert_equal 'shell', Observe.tool_family(' Bash ')
    assert_equal 'file_write', Observe.tool_family('multi_edit')
    assert_equal 'mcp', Observe.tool_family('MCP.server.tool')
    assert_equal 'web', Observe.tool_family('WebFetch')
    assert_equal 'unknown_tool', Observe.tool_family('/home/alice/bin/thing')
  end

  def test_default_policy_drops_everything
    policy = PayloadPolicy.new
    assert_equal :drop, policy.action('bash')
    assert_equal policy, PayloadPolicy.from_h({})
    assert_equal ['[REDACTED:tool_output:shell]', { 'tool_output' => 1 }],
                 policy.redact_text(r, 'bash', :output, 'anything')
  end

  def test_mask_and_pass
    policy = PayloadPolicy.builtin.with_tool('echo', :pass)
    value, = policy.redact_value(r, 'BASH', :input,
                                 { 'command' => "curl -H 'x-api-key: abcdef123456' https://h", 'timeout' => 5 })
    assert_equal({ 'command' => "curl -H 'x-api-key: [REDACTED:api_key_header]' https://h", 'timeout' => 5 }, value)
    assert_equal ['bob@example.com', {}], policy.redact_text(r, 'echo', :output, 'bob@example.com')
  end

  def test_shell_text_is_masked
    assert_equal 'cat [REDACTED:local_path]',
                 PayloadPolicy.builtin.redact_text(r, 'bash', :input, 'cat /home/alice/.env').first
  end

  def test_golden_matches_builtin
    json = RustCrate.json('tests/golden/payload_policy.json')
    assert_equal PayloadPolicy.builtin, PayloadPolicy.from_h(json)
    assert_equal json, PayloadPolicy.builtin.to_h
    assert_equal json, JSON.parse(PayloadPolicy.from_json(JSON.generate(json)).to_json)
  end

  def test_with_default_and_unknown_actions
    assert_equal :mask, PayloadPolicy.new.with_default('mask').action('anything')
    assert_raises(ArgumentError) { PayloadPolicy.from_h('default' => 'log') }
    assert_raises(ArgumentError) { PayloadPolicy.new.redact_text(r, 'x', :sideways, 'y') }
  end
end
