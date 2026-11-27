# frozen_string_literal: true

require 'minitest/autorun'
%w[openai azure_openai deepseek fireworks groq mistral opencode openrouter perplexity together xai google].each do |p|
  require "cosmos/llm/providers/#{p}"
end

class TestChatCompletionsResponse < Minitest::Test
  P = Cosmos::Llm::Providers

  # Keyed by the legacy constant name: most of these now name one shared
  # class, so the class's own name would not tell the tests apart.
  RESPONSE_CLASSES = {
    'OpenAIResponse' => P::OpenAI::OpenAIResponse, 'AzureOpenaiResponse' => P::AzureOpenai::AzureOpenaiResponse,
    'DeepSeekResponse' => P::DeepSeek::DeepSeekResponse, 'FireworksResponse' => P::Fireworks::FireworksResponse,
    'GroqResponse' => P::Groq::GroqResponse, 'MistralResponse' => P::Mistral::MistralResponse,
    'OpencodeResponse' => P::Opencode::OpencodeResponse, 'OpenRouterResponse' => P::OpenRouter::OpenRouterResponse,
    'PerplexityResponse' => P::Perplexity::PerplexityResponse, 'TogetherResponse' => P::Together::TogetherResponse,
    'XaiResponse' => P::Xai::XaiResponse
  }.freeze

  TOOL_BODY = {
    'choices' => [{
      'finish_reason' => 'tool_calls',
      'message' => {
        'role' => 'assistant', 'content' => nil,
        'tool_calls' => [{ 'id' => 'call_1', 'type' => 'function',
                           'function' => { 'name' => 'calc', 'arguments' => '{"a":1}' } }]
      }
    }],
    'usage' => { 'prompt_tokens' => 10, 'completion_tokens' => 5, 'total_tokens' => 15 }
  }.freeze

  TEXT_BODY = { 'choices' => [{ 'finish_reason' => 'stop', 'message' => { 'content' => 'hi' } }] }.freeze

  RESPONSE_CLASSES.each do |name, klass|
    define_method("test_#{name}_reads_tool_calls_and_usage") do
      response = klass.new(TOOL_BODY)

      assert response.tool_use?
      assert_equal [{ 'id' => 'call_1', 'name' => 'calc', 'input' => { 'a' => 1 } }], response.tool_calls
      assert_equal '', response.text
      assert_equal 15, response.usage['total_tokens']
    end

    define_method("test_#{name}_reads_plain_text") do
      response = klass.new(TEXT_BODY)

      refute response.tool_use?
      assert_equal [], response.tool_calls
      assert_equal 'hi', response.text
      assert_nil response.usage
    end
  end

  def test_tool_calls_without_tool_calls_finish_reason_still_count
    body = { 'choices' => [{ 'finish_reason' => 'stop', 'message' => TOOL_BODY['choices'][0]['message'] }] }

    assert P::OpenAI::OpenAIResponse.new(body).tool_use?
  end

  def test_malformed_arguments_become_empty_input
    body = Marshal.load(Marshal.dump(TOOL_BODY))
    body['choices'][0]['message']['tool_calls'][0]['function']['arguments'] = '{not json'

    assert_equal({}, P::OpenAI::OpenAIResponse.new(body).tool_calls.first['input'])
  end

  def test_google_exposes_usage_metadata
    response = P::Google::GoogleResponse.new('candidates' => [], 'usageMetadata' => { 'totalTokenCount' => 7 })

    assert_equal 7, response.raw_usage['totalTokenCount']
    assert_equal 7, response.usage.total_tokens
  end
end
