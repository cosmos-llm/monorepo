# frozen_string_literal: true

require_relative 'test_helper'

# Runs the Rust crate's tests/fixtures/redaction.json: sample inputs and the
# output and counts the built-in rules must produce. The Rust crate runs the
# same file, so both implementations agree case by case.
class TestFixtures < Minitest::Test
  Observe = Cosmos::Llm::Observe

  def fixtures
    @fixtures ||= RustCrate.json('tests/fixtures/redaction.json')
  end

  def run_case(redactor, mode, text)
    mode == 'mask' ? redactor.mask(text) : redactor.redact(text)
  end

  def test_fixtures_are_for_these_rules
    assert_equal 1, fixtures['v']
    assert_equal Observe::Redactor.builtin.version, fixtures['rules_version']
  end

  def test_every_fixture_matches_and_is_idempotent
    redactor = Observe::Redactor.builtin
    failures = fixtures['cases'].filter_map do |c|
      out, counts = run_case(redactor, c['mode'], c['input'])
      if out != c['output'] || counts != c['counts']
        next "#{c['name']}:\n  got      #{out.inspect} #{counts}\n  expected #{c['output'].inspect} #{c['counts']}"
      end

      again, again_counts = run_case(redactor, c['mode'], out)
      "#{c['name']}: not idempotent: #{again.inspect} #{again_counts}" if again != out || !again_counts.empty?
    end
    assert_empty failures, failures.join("\n")
  end

  def test_rules_file_round_trips
    json = RustCrate.json('data/redaction_rules.json')
    assert_equal json, Observe::RuleSet.from_h(json).to_h
    assert_equal json, JSON.parse(Observe::RuleSet.builtin.to_json)
  end

  def test_builtin_rules_are_ordered
    kinds = Observe::RuleSet.builtin.rules.map(&:kind)
    assert_operator kinds.index('langfuse'), :<, kinds.index('openai')
    assert_operator kinds.index('anthropic'), :<, kinds.index('openai')
    assert_operator kinds.index('jwt'), :<, kinds.index('bearer')
    assert_operator kinds.index('api_key_query'), :<, kinds.index('api_key_header')
    assert_operator kinds.index('card'), :<, kinds.index('phone')
  end

  # The rules must stay inside the subset both engines read the same way.
  def test_builtin_patterns_avoid_engine_specific_syntax
    set = Observe::RuleSet.builtin
    (set.rules + set.path_rules).each do |rule|
      refute_match(/\(\?(?:[=!]|<[=!])/, rule.pattern, "#{rule.kind}: look-around")
      outside_classes = rule.pattern.gsub(/\\./, '').gsub(/\[[^\]]*\]/, '')
      refute_match(/[\^$]/, outside_classes, "#{rule.kind}: ^ and $ anchor differently")
      refute_match(/\(\?[a-z]*[sm]/, rule.pattern, "#{rule.kind}: s/m flags")
    end
  end
end
