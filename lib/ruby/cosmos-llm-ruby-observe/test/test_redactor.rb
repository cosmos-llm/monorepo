# frozen_string_literal: true

require_relative 'test_helper'

class TestRedactor < Minitest::Test
  Observe = Cosmos::Llm::Observe

  def r
    Observe::Redactor.builtin
  end

  def test_a_known_secret_is_redacted_first
    s = r.with_secret('mcp_token', 'tok.3f9a+')
    assert_equal ['auth [REDACTED:mcp_token] ok', { 'mcp_token' => 1 }], s.redact('auth tok.3f9a+ ok')
    assert_equal 'tok-3f9a', s.redact('tok-3f9a').first
    assert_same r, r.with_secret('mcp_token', '')
    assert_equal r.rules.length + 1, s.rules.length
  end

  def test_langfuse_is_not_reported_as_openai
    text, counts = r.redact('sk-lf-1234567890abcdef1234')
    assert_equal '[REDACTED:langfuse]', text
    assert_equal({ 'langfuse' => 1 }, counts)
  end

  def test_luhn_failing_sixteen_digits_survive
    assert_equal ['order 4111111111111112 shipped', {}], r.redact('order 4111111111111112 shipped')
    assert_equal 'card [REDACTED:card]', r.redact('card 4111111111111111').first
  end

  def test_redacting_twice_is_a_no_op
    input = 'Authorization: Bearer abcdefghijklmnopqrstuvwxyz ' \
            'x-api-key: secretvalue123 https://h/p?key=abc&x=1 ' \
            'ip 10.0.0.1 call (415) 555-1234 jwt eyJa.eyJb.c'
    once, counts = r.redact(input)
    refute_empty counts
    assert_equal [once, {}], r.redact(once)
  end

  def test_secret_group_keeps_the_label
    assert_equal 'Authorization: Bearer [REDACTED:bearer]',
                 r.redact('Authorization: Bearer abcdefghijklmnopqrstuvwxyz').first
  end

  def test_counts_are_sorted_by_kind
    _, counts = r.redact('bob@example.com sk-lf-1234567890abcdef1234 10.0.0.1')
    assert_equal %w[email ipv4 langfuse], counts.keys
  end

  def test_mask_also_hides_home_paths
    text, counts = r.mask('see /Users/bob/x.txt and C:\\Users\\bob\\y.txt')
    assert_equal 'see [REDACTED:local_path] and [REDACTED:local_path]', text
    assert_equal 2, counts['local_path']
    assert_equal 'see /home/bob/x', r.redact('see /home/bob/x').first
    assert_equal 'cat [REDACTED:local_path]', r.redact_paths('cat /home/alice/.env').first
  end

  def test_bad_pattern_is_reported
    set = Observe::RuleSet.builtin
    set = set.with(rules: set.rules + [Observe::RuleSpec.new(kind: 'broken', pattern: '(unclosed')])
    err = assert_raises(Observe::RuleError) { Observe::Redactor.new(set) }
    assert_equal 'broken', err.kind
    assert_equal set.rules.length - 1, err.index
  end

  def test_unknown_validator_is_rejected
    assert_raises(ArgumentError) do
      Observe::RuleSpec.from_h('kind' => 'x', 'pattern' => 'x', 'validator' => 'iban')
    end
  end

  def test_custom_rules_from_a_hash
    redactor = Observe::Redactor.new('v' => 1, 'version' => 'test',
                                     'rules' => [{ 'kind' => 'ticket', 'pattern' => 'TKT-[0-9]+' }])
    assert_equal ['see [REDACTED:ticket]', { 'ticket' => 1 }], redactor.redact('see TKT-42')
    assert_equal 'test', redactor.version
  end

  def test_input_is_not_returned_or_mutated
    input = +'nothing here'
    out, = r.redact(input)
    refute_same input, out
    assert_equal 'nothing here', input
  end

  def test_invalid_and_binary_input_becomes_utf8
    out, counts = r.redact("bob@example.com \xFF".b)
    assert_equal "[REDACTED:email] \uFFFD", out
    assert_equal Encoding::UTF_8, out.encoding
    assert_equal({ 'email' => 1 }, counts)
  end

  def test_luhn
    assert Observe.luhn_valid?('4111111111111111')
    assert Observe.luhn_valid?('5500-0000-0000-0004')
    assert Observe.luhn_valid?('378282246310005')
    refute Observe.luhn_valid?('4111111111111112')
    refute Observe.luhn_valid?('1234567890123456')
    refute Observe.luhn_valid?('41111111111111111111')
    refute Observe.luhn_valid?('0')
  end

  def test_module_shortcuts
    assert_equal '[REDACTED:email]', Observe.redact('bob@example.com').first
    assert_equal '[REDACTED:local_path]', Observe.mask('/home/bob/x').first
    assert_equal '[REDACTED:email]', Observe.placeholder(:email)
  end
end
