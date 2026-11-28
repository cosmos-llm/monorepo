# frozen_string_literal: true

require 'minitest/autorun'
require 'webmock/minitest'
require 'cosmos/llm'
require 'cosmos/llm/providers'

Cosmos::Llm.configuration.clear

class TestProviderIsoquant < Minitest::Test
  MODEL = 'deepseek-v4.1-flash-1017-fast'
  URL = 'https://api.isoquant.ai/v1'

  def setup
    WebMock.disable_net_connect!
    @provider = Cosmos::Llm::Providers::Isoquant.new(api_key: 'test_api_key')
  end

  def teardown
    WebMock.reset!
  end

  def test_default_api_key
    ENV['ISOQUANT_API_KEY'] = 'env_api_key'
    provider = Cosmos::Llm::Providers::Isoquant.new
    assert_equal 'env_api_key', provider.default_api_key
  ensure
    ENV.delete('ISOQUANT_API_KEY')
  end

  def test_completion
    body = { choices: [{ message: { role: 'assistant', content: 'Test response' }, finish_reason: 'stop' }] }.to_json
    stub_request(:post, "#{URL}/chat/completions")
      .with(headers: { 'Authorization' => 'Bearer test_api_key' })
      .to_return(status: 200, body: body, headers: { 'Content-Type' => 'application/json' })

    response = @provider.completion(model: MODEL, messages: [{ role: 'user', content: 'Hello' }])

    assert_instance_of Cosmos::Llm::Providers::Isoquant::IsoquantResponse, response
    assert_equal 'Test response', response.choices.first.to_s
  end

  def test_completion_with_tool_calls
    body = {
      choices: [{
        message: {
          role: 'assistant',
          content: nil,
          tool_calls: [{ id: 'call_1', type: 'function',
                         function: { name: 'get_weather', arguments: '{"city":"Paris"}' } }]
        },
        finish_reason: 'tool_calls'
      }]
    }.to_json
    stub_request(:post, "#{URL}/chat/completions")
      .to_return(status: 200, body: body, headers: { 'Content-Type' => 'application/json' })

    response = @provider.completion(model: MODEL, messages: [{ role: 'user', content: 'Weather?' }])

    assert response.tool_use?
    assert_equal 1, response.tool_calls.length
  end

  def test_zero_data_retention_header
    provider = Cosmos::Llm::Providers::Isoquant.new(api_key: 'test_api_key', zero_data_retention: true)
    stub_request(:post, "#{URL}/chat/completions")
      .with(headers: { 'Isoquant-ZDR' => 'required' })
      .to_return(status: 200, body: { choices: [{ message: { role: 'assistant', content: 'ok' } }] }.to_json,
                 headers: { 'Content-Type' => 'application/json' })

    assert_equal 'ok', provider.completion(model: MODEL, messages: []).choices.first.to_s
  end

  def test_base_url_override
    provider = Cosmos::Llm::Providers::Isoquant.new(api_key: 'k', base_url: 'http://localhost:9999/v1')
    stub_request(:get, 'http://localhost:9999/v1/models')
      .to_return(status: 200, body: { data: [{ id: MODEL }] }.to_json,
                 headers: { 'Content-Type' => 'application/json' })

    assert_equal [MODEL], provider.models
  end

  def test_models
    stub_request(:get, "#{URL}/models")
      .to_return(status: 200, body: { data: [{ id: MODEL }, { id: 'glm-5.3-flash' }] }.to_json,
                 headers: { 'Content-Type' => 'application/json' })

    models = @provider.models

    assert_includes models, MODEL
    assert_includes models, 'glm-5.3-flash'
  end

  def test_embedding_not_supported
    assert_raises(Cosmos::Llm::UnsupportedOperationError) { @provider.embedding(model: MODEL, input: 'x') }
  end

  def test_stream
    chunks = [{ choices: [{ delta: { content: 'Hello' } }] }, { choices: [{ delta: { content: ' world' } }] },
              { choices: [], usage: { prompt_tokens: 3, completion_tokens: 2, total_tokens: 5 } }]
    body = "#{chunks.map { |chunk| "data: #{chunk.to_json}\n\n" }.join}data: [DONE]\n\n"
    stub_request(:post, "#{URL}/chat/completions")
      .to_return(status: 200, body: body, headers: { 'Content-Type' => 'text/event-stream' })

    streamed = +''
    usage = nil
    @provider.stream(model: MODEL, messages: [{ role: 'user', content: 'Hello' }],
                     stream_options: { include_usage: true }) do |chunk|
      streamed << chunk.to_s
      usage ||= chunk.usage
    end

    assert_equal 'Hello world', streamed
    assert_equal 5, usage['total_tokens']
  end

  def test_authentication_error
    stub_request(:post, "#{URL}/chat/completions")
      .to_return(status: 401, body: { error: { message: 'Unauthorized' } }.to_json,
                 headers: { 'Content-Type' => 'application/json' })

    assert_raises(Cosmos::Llm::AuthenticationError) { @provider.completion(model: MODEL, messages: []) }
  end

  def test_rate_limit_error
    stub_request(:post, "#{URL}/chat/completions")
      .to_return(status: 429, body: { error: { message: 'Rate limit exceeded' } }.to_json,
                 headers: { 'Content-Type' => 'application/json' })

    error = assert_raises(Cosmos::Llm::RateLimitError) { @provider.completion(model: MODEL, messages: []) }
    assert_includes error.message, 'Rate limit exceeded'
  end
end
