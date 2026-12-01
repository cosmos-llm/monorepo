# frozen_string_literal: true

require_relative 'test_helper'
require 'cosmos/llm'

# Retryability of what a prediction raises (lib/TODO/-1035). Ports the
# Rust crate's retry_tests in src/error.rs.
class TestRetryable < Minitest::Test
  P = Cosmos::Llm::Predict

  # Stands in for another gem's model error that knows its own answer
  # (Cosmos::Llm::Backend::HarnessError).
  class UsageLimit < StandardError
    def retryable?
      false
    end
  end

  def wrapped(cause_error)
    raise cause_error
  rescue StandardError
    begin
      raise 'outer'
    rescue StandardError => e
      e
    end
  end

  def test_the_clients_classification_survives
    quota = Cosmos::Llm::InsufficientQuotaError.new('Insufficient credits', provider: 'openrouter')
    refute P.retryable?(quota)

    limited = Cosmos::Llm::RateLimitError.new('slow down', provider: 'openai', retry_after: 7)
    assert P.retryable?(limited)
    assert_equal 7, P.retry_after(limited)

    refute P.retryable?(Cosmos::Llm::AuthenticationError.new('bad key'))
    refute P.retryable?(wrapped(quota)), 'found through the cause chain'
    assert_equal 7, P.retry_after(wrapped(limited))
  end

  def test_unknown_model_errors_are_transient
    e = RuntimeError.new('boom')
    assert P.retryable?(e)
    assert_nil P.retry_after(e)
    assert P::Error.new('the provider reported an error mid-reply').retryable?
  end

  def test_a_classified_error_is_found_through_a_wrapper
    refute P.retryable?(wrapped(P::ClassifiedError.permanent('not logged in')))
    transient = P::ClassifiedError.transient(RuntimeError.new('crashed'), retry_after: 3)
    assert transient.retryable?
    assert_equal 3, transient.retry_after
    assert_equal 'crashed', transient.message
    assert_equal 3, P.retry_after(wrapped(transient))
    # A mid-reply error caused by a classified one asks it.
    refute(begin
      begin
        raise P::ClassifiedError.permanent('usage limit')
      rescue P::ClassifiedError
        raise P::Error, 'mid-reply'
      end
    rescue P::Error => e
      e.retryable?
    end)
  end

  def test_a_model_error_that_answers_retryable_is_read
    refute P.retryable?(UsageLimit.new('usage limit reached'))
    assert_nil P.retry_after(UsageLimit.new('x'))
  end

  def test_output_problems_and_settings_problems
    assert P::ParseError.new('no json').retryable?
    refute P::TruncatedError.new(max_tokens: 10).retryable?
    refute P::RefusedError.new(reason: 'content_filter').retryable?
    refute P::ConfigurationError.new('no model').retryable?
    refute P.retryable?(Cosmos::Llm::Signature::Error.new('bad signature'))
    assert_nil P::ParseError.new('no json').retry_after
  end
end

# A client's identity keys its cached replies (lib/TODO/-1033).
class TestCacheIdentity < Minitest::Test
  P = Cosmos::Llm::Predict

  # A FakeClient that names itself, as Cosmos::Llm::Backend::HarnessModel does.
  class NamedClient < FakeClient
    def initialize(identity, *replies)
      @identity = identity
      super(*replies)
    end

    attr_reader :identity
  end

  def test_cached_replies_never_cross_identities
    cache = P::Cache.new
    a = NamedClient.new('backend:claude', "[[ ## answer ## ]]\nfrom claude")
    b = NamedClient.new('backend:gemini', "[[ ## answer ## ]]\nfrom gemini")
    ask = ->(client) { P::Predict.new('question -> answer', client: client, cache: cache).call(question: 'q') }
    assert_equal 'from claude', ask.call(a).answer
    assert_equal 'from gemini', ask.call(b).answer
    assert ask.call(a).cached
    assert_equal [1, 1], [a.call_count, b.call_count]
  end
end
