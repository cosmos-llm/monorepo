# frozen_string_literal: true

require_relative 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

# A reply cut off at the token limit or withheld by the provider is not an
# answer: predict raises instead of parsing it, retrying it, or caching it.
class TestFinishReason < Minitest::Test
  include Cosmos::Llm::TestHelper

  Predict = Cosmos::Llm::Predict::Predict
  JsonAdapter = Cosmos::Llm::Predict::Adapters::JsonAdapter

  def predictor(**options)
    Predict.new('question -> answer', client: Cosmos::Llm.new(:scripted), adapter: JsonAdapter.new, **options)
  end

  def test_a_truncated_reply_raises_with_the_partial_text_and_is_not_retried
    stub_replies reply('{"answer": "fo', finish_reason: 'length', usage: usage(prompt_tokens: 9, completion_tokens: 4))

    error = assert_raises(Cosmos::Llm::Predict::TruncatedError) { predictor.call(question: 'Q?') }

    assert_equal '{"answer": "fo', error.completion
    assert_equal Cosmos::Llm::Predict.settings.max_tokens, error.max_tokens
    assert_equal 4, error.usage.completion_tokens
    assert scripted_replies.done?
  end

  def test_provider_specific_truncation_and_refusal_reasons_are_recognised
    stub_replies reply('{"answer": "x"}', finish_reason: 'MAX_TOKENS'),
                 reply('', finish_reason: 'refusal'),
                 reply('', finish_reason: 'SAFETY')

    assert_raises(Cosmos::Llm::Predict::TruncatedError) { predictor.call(question: 'Q?') }
    refused = assert_raises(Cosmos::Llm::Predict::RefusedError) { predictor.call(question: 'Q?') }
    assert_equal 'refusal', refused.reason
    assert_equal 'SAFETY', assert_raises(Cosmos::Llm::Predict::RefusedError) { predictor.call(question: 'Q?') }.reason
  end

  def test_a_truncated_reply_is_not_cached
    cache = Cosmos::Llm::Predict::Cache.new
    stub_replies reply('{"answer": "fo', finish_reason: 'length'), '{"answer": "four"}'

    assert_raises(Cosmos::Llm::Predict::TruncatedError) { predictor(cache: cache).call(question: 'Q?') }
    prediction = predictor(cache: cache).call(question: 'Q?')

    assert_equal 'four', prediction.answer
    refute prediction.cached?
  end

  def test_normal_finish_reasons_parse_as_before
    stub_replies reply('{"answer": "four"}', finish_reason: 'end_turn')

    assert_equal 'four', predictor.call(question: 'Q?').answer
  end

  def test_usage_is_summed_over_parse_retries
    stub_replies reply('not json', usage: usage(prompt_tokens: 10, completion_tokens: 2)),
                 reply('{"answer": "four"}', usage: usage(prompt_tokens: 20, completion_tokens: 3))

    prediction = predictor.call(question: 'Q?')

    assert_equal 30, prediction.usage.prompt_tokens
    assert_equal 5, prediction.usage.completion_tokens
  end
end
