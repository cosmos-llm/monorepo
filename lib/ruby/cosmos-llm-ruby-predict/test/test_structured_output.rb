# frozen_string_literal: true

require_relative 'test_helper'
require 'json'
require 'webmock/minitest'
require 'cosmos/llm'

# Native structured output in predict: the JSON adapter sends the schema when
# the client's provider has structured output, and falls back to the prompt
# and the parse-and-retry loop when it does not.
class TestStructuredOutput < Minitest::Test
  Predict = Cosmos::Llm::Predict::Predict
  JsonAdapter = Cosmos::Llm::Predict::Adapters::JsonAdapter
  ANTHROPIC = 'https://api.anthropic.com/v1/messages'
  SIGNATURE = 'question -> answer, confidence: number'

  # A FakeClient that answers +structured_output?+.
  class StructuredClient < FakeClient
    def initialize(*replies, structured:)
      super(*replies)
      @structured = structured
    end

    def structured_output?
      @structured
    end
  end

  def native
    JsonAdapter.new(native_structured_output: true)
  end

  def anthropic_reply(text)
    { 'id' => 'msg_1', 'type' => 'message', 'role' => 'assistant', 'model' => 'claude-sonnet-4-6',
      'content' => [{ 'type' => 'text', 'text' => text }], 'stop_reason' => 'end_turn',
      'usage' => { 'input_tokens' => 20, 'output_tokens' => 8 } }
  end

  # Answers Anthropic with +replies+ in order and returns the request bodies.
  def serve_anthropic(*replies)
    bodies = []
    stub_request(:post, ANTHROPIC).to_return do |req|
      bodies << JSON.parse(req.body)
      { status: 200, body: JSON.generate(anthropic_reply(replies.shift)),
        headers: { 'Content-Type' => 'application/json' } }
    end
    bodies
  end

  def anthropic_client
    Cosmos::Llm::Client.new(:anthropic, api_key: 'k', model: 'claude-sonnet-4-6')
  end

  def test_anthropic_gets_the_schema_as_output_config_and_returns_typed_outputs
    bodies = serve_anthropic('{"answer": "four", "confidence": 0.9}')
    predictor = Predict.new(SIGNATURE, client: anthropic_client, adapter: native)

    prediction = predictor.call(question: 'What is 2+2?')

    assert_equal 'four', prediction.answer
    assert_in_delta 0.9, prediction.confidence
    assert_equal predictor.signature.output_json_schema, bodies.first.dig('output_config', 'format', 'schema')
    refute bodies.first.key?('response_format')
  end

  def test_the_parse_retry_loop_still_runs_with_native_output
    bodies = serve_anthropic('not json', '{"answer": "four", "confidence": 1}')
    predictor = Predict.new(SIGNATURE, client: anthropic_client, adapter: native)

    assert_equal 'four', predictor.call(question: 'What is 2+2?').answer
    assert_equal 2, bodies.size
    assert bodies.last.key?('output_config')
  end

  def test_a_client_without_structured_output_gets_the_prompt_only
    client = StructuredClient.new('{"answer": "four", "confidence": 0.5}', structured: false)

    prediction = Predict.new(SIGNATURE, client: client, adapter: native).call(question: 'What is 2+2?')

    assert_equal 'four', prediction.answer
    refute client.requests.first.key?(:response_format)
    assert_match(/single JSON object/, client.requests.first[:messages].first[:content])
  end

  def test_a_cohere_client_falls_back_to_the_prompt
    client = Cosmos::Llm::Client.new(:cohere, api_key: 'k')

    assert_empty native.request_params(Cosmos::Llm::Signature.coerce(SIGNATURE), client: client)
  end

  def test_a_client_with_structured_output_gets_the_schema
    client = StructuredClient.new('{"answer": "four", "confidence": 0.5}', structured: true)
    Predict.new(SIGNATURE, client: client, adapter: native).call(question: 'What is 2+2?')

    format = client.requests.first[:response_format]

    assert_equal 'json_schema', format[:type]
    assert format[:json_schema][:strict]
  end

  def test_strict_is_off_when_an_output_is_optional
    signature = Class.new(Cosmos::Llm::Signature) do
      input :question
      output :answer
      output :note, required: false
    end

    refute native.request_params(signature)[:response_format][:json_schema][:strict]
  end

  def test_an_adapter_without_a_client_keyword_still_works
    adapter = Class.new(JsonAdapter) do
      def request_params(_signature)
        { metadata: 'x' }
      end
    end.new
    client = FakeClient.new('{"answer": "four", "confidence": 1}')
    Predict.new(SIGNATURE, client: client, adapter: adapter).call(question: 'Why?')

    assert_equal 'x', client.requests.first[:metadata]
  end
end
