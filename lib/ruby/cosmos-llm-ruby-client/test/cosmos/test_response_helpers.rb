# frozen_string_literal: true

require_relative '../test_helper'
require 'minitest/autorun'
require 'ostruct'
require 'cosmos/llm/response_helpers'

class TestResponseHelpers < Minitest::Test
  def setup
    @sample_response = OpenStruct.new(
      choices: [
        OpenStruct.new(
          message: OpenStruct.new(content: 'Hello, world!'),
          finish_reason: 'stop'
        )
      ],
      usage: OpenStruct.new(
        prompt_tokens: 10,
        completion_tokens: 5,
        total_tokens: 15
      ),
      model: 'gpt-4'
    )

    @multi_choice_response = OpenStruct.new(
      choices: [
        OpenStruct.new(message: OpenStruct.new(content: 'First response')),
        OpenStruct.new(message: OpenStruct.new(content: 'Second response')),
        OpenStruct.new(message: OpenStruct.new(content: 'Third response'))
      ]
    )

    @truncated_response = OpenStruct.new(
      choices: [
        OpenStruct.new(
          message: OpenStruct.new(content: 'Truncated text'),
          finish_reason: 'length'
        )
      ]
    )
  end

  def test_extract_content_from_valid_response
    content = Cosmos::Llm::ResponseHelpers.extract_content(@sample_response)
    assert_equal 'Hello, world!', content
  end

  def test_extract_content_from_nil_response
    content = Cosmos::Llm::ResponseHelpers.extract_content(nil)
    assert_nil content
  end

  def test_extract_content_from_response_without_choices
    response = OpenStruct.new(usage: {})
    content = Cosmos::Llm::ResponseHelpers.extract_content(response)
    assert_nil content
  end

  def test_extract_content_from_empty_choices
    response = OpenStruct.new(choices: [])
    content = Cosmos::Llm::ResponseHelpers.extract_content(response)
    assert_nil content
  end

  def test_extract_content_from_choice_without_message
    response = OpenStruct.new(choices: [OpenStruct.new(finish_reason: 'stop')])
    content = Cosmos::Llm::ResponseHelpers.extract_content(response)
    assert_nil content
  end

  def test_extract_content_from_message_without_content
    response = OpenStruct.new(
      choices: [OpenStruct.new(message: OpenStruct.new(role: 'assistant'))]
    )
    content = Cosmos::Llm::ResponseHelpers.extract_content(response)
    assert_nil content
  end

  def test_all_contents_from_multi_choice_response
    contents = Cosmos::Llm::ResponseHelpers.all_contents(@multi_choice_response)
    assert_equal 3, contents.length
    assert_equal 'First response', contents[0]
    assert_equal 'Second response', contents[1]
    assert_equal 'Third response', contents[2]
  end

  def test_all_contents_from_nil_response
    contents = Cosmos::Llm::ResponseHelpers.all_contents(nil)
    assert_equal [], contents
  end

  def test_all_contents_filters_invalid_choices
    response = OpenStruct.new(
      choices: [
        OpenStruct.new(message: OpenStruct.new(content: 'Valid')),
        OpenStruct.new(finish_reason: 'stop'), # No message
        OpenStruct.new(message: OpenStruct.new(content: 'Also valid'))
      ]
    )
    contents = Cosmos::Llm::ResponseHelpers.all_contents(response)
    assert_equal 2, contents.length
    assert_equal ['Valid', 'Also valid'], contents
  end

  def test_token_usage_from_valid_response
    usage = Cosmos::Llm::ResponseHelpers.token_usage(@sample_response)
    assert_equal 10, usage[:prompt_tokens]
    assert_equal 5, usage[:completion_tokens]
    assert_equal 15, usage[:total_tokens]
  end

  def test_token_usage_from_nil_response
    usage = Cosmos::Llm::ResponseHelpers.token_usage(nil)
    assert_nil usage
  end

  def test_token_usage_from_response_without_usage
    response = OpenStruct.new(choices: [])
    usage = Cosmos::Llm::ResponseHelpers.token_usage(response)
    assert_nil usage
  end

  def test_finish_reason_from_valid_response
    reason = Cosmos::Llm::ResponseHelpers.finish_reason(@sample_response)
    assert_equal 'stop', reason
  end

  def test_finish_reason_from_truncated_response
    reason = Cosmos::Llm::ResponseHelpers.finish_reason(@truncated_response)
    assert_equal 'length', reason
  end

  def test_finish_reason_from_nil_response
    reason = Cosmos::Llm::ResponseHelpers.finish_reason(nil)
    assert_nil reason
  end

  def test_finish_reason_from_empty_choices
    response = OpenStruct.new(choices: [])
    reason = Cosmos::Llm::ResponseHelpers.finish_reason(response)
    assert_nil reason
  end

  def test_truncated_returns_true_for_length_finish_reason
    assert Cosmos::Llm::ResponseHelpers.truncated?(@truncated_response)
  end

  def test_truncated_returns_false_for_stop_finish_reason
    refute Cosmos::Llm::ResponseHelpers.truncated?(@sample_response)
  end

  def test_truncated_returns_false_for_nil_response
    refute Cosmos::Llm::ResponseHelpers.truncated?(nil)
  end

  def test_to_hash_returns_complete_hash
    hash = Cosmos::Llm::ResponseHelpers.to_hash(@sample_response)

    assert_equal 'Hello, world!', hash[:content]
    assert_equal 'stop', hash[:finish_reason]
    assert_equal 10, hash[:tokens][:prompt_tokens]
    assert_equal 5, hash[:tokens][:completion_tokens]
    assert_equal 15, hash[:tokens][:total_tokens]
    assert_equal ['Hello, world!'], hash[:all_contents]
  end

  def test_to_hash_with_multi_choice_response
    hash = Cosmos::Llm::ResponseHelpers.to_hash(@multi_choice_response)

    assert_equal 'First response', hash[:content]
    assert_equal ['First response', 'Second response', 'Third response'], hash[:all_contents]
  end

  def test_model_used_from_valid_response
    model = Cosmos::Llm::ResponseHelpers.model_used(@sample_response)
    assert_equal 'gpt-4', model
  end

  def test_model_used_from_nil_response
    model = Cosmos::Llm::ResponseHelpers.model_used(nil)
    assert_nil model
  end

  def test_model_used_from_response_without_model
    response = OpenStruct.new(choices: [])
    model = Cosmos::Llm::ResponseHelpers.model_used(response)
    assert_nil model
  end

  def test_token_usage_reads_an_anthropic_hash_with_cache_tokens
    response = OpenStruct.new(usage: { 'input_tokens' => 10, 'output_tokens' => 5, 'cache_read_input_tokens' => 90 })
    usage = Cosmos::Llm::ResponseHelpers.token_usage(response)

    assert_equal({ prompt_tokens: 100, completion_tokens: 5, total_tokens: 105 }, usage)
  end

  def test_estimate_cost_is_gone
    refute_respond_to Cosmos::Llm::ResponseHelpers, :estimate_cost
  end
end
