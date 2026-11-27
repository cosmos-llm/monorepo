# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'timeout'
require 'cosmos/llm/errors'

# Runs the Rust crate's provider error pattern table, which this gem reads in
# place: every rule's examples and counter-examples, plus the error-class
# rules of Cosmos::Llm::Failure.
class TestFailure < Minitest::Test
  Failure = Cosmos::Llm::Failure
  Llm = Cosmos::Llm

  def table
    Failure::PatternTable.builtin
  end

  def misclassified(rule)
    rule.examples.filter_map do |example|
      got = Failure.classify_text(example)&.id
      "#{example.inspect}: want #{rule.id}, got #{got.inspect}" unless got == rule.id
    end
  end

  def test_every_example_classifies_to_its_rule
    table.rules.each { |rule| refute_empty rule.examples, "#{rule.id} has no examples" }
    wrong = table.rules.flat_map { |rule| misclassified(rule) }
    assert_empty wrong, wrong.join("\n")
  end

  def test_no_counter_example_classifies_to_its_rule
    table.rules.each do |rule|
      rule.counter_examples.each do |counter|
        refute_equal rule.category, Failure.classify_text(counter)&.category, "#{counter.inspect} matched #{rule.id}"
      end
    end
  end

  def test_checking_quota_is_not_hard_quota
    assert_nil Failure.classify_text('checking quota')
    refute_equal :insufficient_quota,
                 Failure.classify_text('checking quota before the request: 429 Too Many Requests')&.category
  end

  def test_table_round_trips_the_json
    json = JSON.parse(File.read(Failure::PATTERNS_PATH, encoding: Encoding::UTF_8))
    assert_equal json, Failure::PatternTable.from_h(json).to_h
    assert_equal 1, table.version
  end

  def test_rule_ids_are_unique_and_priority_follows_the_spec
    ids = table.rules.map(&:id)
    assert_equal ids.uniq, ids
    order = table.rules.map(&:category)
    chain = %i[context_length model_not_found invalid_request authentication insufficient_quota rate_limit
               empty_output timeout tool_error]
    chain.each_cons(2) { |a, b| assert_operator order.index(a), :<, order.index(b), "#{a} before #{b}" }
  end

  def test_specific_classes_are_not_overridden_by_text
    assert_equal Failure::ErrorClass.new(category: :rate_limit, rule: nil),
                 Failure.classify_error(Llm::RateLimitError.new('prompt is too long'))
  end

  def test_a_bad_request_is_refined_to_context_length_but_not_to_timeout
    ctx = Failure.classify_error(Llm::InvalidRequestError.new('400 Error: prefill context too large'))
    assert_equal :context_length, ctx.category
    assert_equal 'context_length', ctx.rule
    param = Failure.classify_error(Llm::InvalidRequestError.new('timeout must be positive'))
    assert_equal :invalid_request, param.category
  end

  def test_a_generic_api_error_is_refined_by_any_rule
    api = Failure.classify_error(Llm::APIError.new('unexpected status 418: Insufficient credits'))
    assert_equal :insufficient_quota, api.category
    assert_equal 'insufficient_quota', api.rule
  end

  def test_a_server_error_is_refined_only_to_context_length
    refined = ->(message) { Failure.classify_error(Llm::ServerError.new(message)).category }
    assert_equal :context_length, refined.call('500 Error: maximum context length')
    assert_equal :server, refined.call('500 Error: rate limit')
  end

  VARIANT_CASES = {
    Llm::APIError => ['api', :api],
    Llm::UnsupportedProviderError => ['unsupported_provider', :configuration],
    Llm::StreamingError => ['streaming', :streaming],
    JSON::ParserError => ['json', :invalid_response],
    Errno::ECONNREFUSED => ['http', :network],
    Timeout::Error => ['http', :timeout],
    RuntimeError => ['exception', :unknown]
  }.freeze

  def test_variants_and_categories
    VARIANT_CASES.each do |klass, (variant, category)|
      assert_equal variant, Failure.variant_name(klass.new), klass.name
      assert_equal category, Failure.error_category(klass.new), klass.name
    end
    assert_equal 'invalid_request', Failure.variant_name(Llm::UnsupportedParameterError.new('stop'))
  end

  def test_error_hooks
    assert_equal :rate_limit, Llm::RateLimitError.new.failure_category
    assert_equal 'rate_limit', Llm::RateLimitError.new.variant_name
  end

  def test_retryable
    assert Failure.retryable?(Llm::ServerError.new)
    assert Failure.retryable?(Errno::ECONNRESET.new)
    refute Failure.retryable?(Llm::AuthenticationError.new)
  end

  def test_http_status_comes_from_a_server_error
    assert_equal 529, Failure.http_status(Llm::ServerError.new('529 Error: Overloaded'))
    assert_nil Failure.http_status(Llm::ServerError.new('Overloaded'))
    assert_nil Failure.http_status(Llm::InvalidRequestError.new('400 Error: bad'))
  end

  def test_a_bad_rule_names_itself
    rules = table.rules.map(&:to_h)
    rules[0]['patterns'] += ['(']
    error = assert_raises(Llm::ConfigurationError) do
      Failure::PatternMatcher.new(Failure::PatternTable.new(version: 1, rules: rules))
    end
    assert_includes error.message, 'context_length'
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
