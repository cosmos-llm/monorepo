# frozen_string_literal: true

require 'test_helper'
require 'webmock/minitest'

# Fixtures shared by the error-mapping and unsupported-option tests.
module ErrorMappingSupport
  L = Cosmos::Llm
  P = Cosmos::Llm::Providers
  JSON_HEADERS = { 'Content-Type' => 'application/json' }.freeze
  USER = [{ role: 'user', content: 'hi' }].freeze

  # slug => [provider class, URL]
  ENDPOINTS = {
    openai: [P::OpenAI, 'https://api.openai.com/v1/chat/completions'],
    openrouter: [P::OpenRouter, 'https://openrouter.ai/api/v1/chat/completions'],
    anthropic: [P::Anthropic, 'https://api.anthropic.com/v1/messages'],
    google: [P::Google, 'https://generativelanguage.googleapis.com/v1beta/models/m:generateContent?key=k'],
    cohere: [P::Cohere, 'https://api.cohere.ai/v2/chat'],
    huggingface: [P::Huggingface, 'https://api-inference.huggingface.co/models/m']
  }.freeze

  def self.openai_error(message, code: nil, type: nil, param: nil)
    { error: { message: message, type: type, code: code, param: param } }
  end

  def self.anthropic_error(type, message) = { type: 'error', error: { type: type, message: message } }

  def self.gemini_error(code, status, message) = { error: { code: code, status: status, message: message } }

  def openai_error(...) = ErrorMappingSupport.openai_error(...)

  def provider(slug, **options)
    klass, = ENDPOINTS.fetch(slug)
    klass.new(api_key: 'k').tap { |p| p.transport = { retry_policy: false, **options } }
  end

  # [slug, status, body, expected class, expected code]
  CASES = [
    [:openai, 429, openai_error('You exceeded your current quota', code: 'insufficient_quota'),
     L::InsufficientQuotaError, 'insufficient_quota'],
    [:openai, 429, openai_error('Rate limit reached for requests', code: 'rate_limit_exceeded'),
     L::RateLimitError, 'rate_limit_exceeded'],
    [:openai, 400, openai_error("This model's maximum context length is 128000 tokens",
                                code: 'context_length_exceeded', type: 'invalid_request_error'),
     L::ContextLengthExceededError, 'context_length_exceeded'],
    [:openai, 400, openai_error('Your request was rejected by the safety system', code: 'content_filter'),
     L::ContentFilterError, 'content_filter'],
    [:openai, 404, openai_error('The model `gpt-9` does not exist', code: 'model_not_found', param: 'model'),
     L::ModelNotFoundError, 'model_not_found'],
    [:openai, 404, openai_error('The model `gpt-9` does not exist', type: 'invalid_request_error'),
     L::ModelNotFoundError, 'invalid_request_error'],
    [:openai, 400, openai_error('400 Error: n_keep >= n_ctx'), L::ContextLengthExceededError, nil],
    [:openai, 400, openai_error('Unrecognized request argument supplied: foo'), L::InvalidRequestError, nil],
    [:openai, 401, openai_error('Unauthorized', code: 'invalid_api_key'), L::AuthenticationError, 'invalid_api_key'],
    [:openai, 403, openai_error('Country not supported'), L::AuthenticationError, nil],
    [:openai, 500, openai_error('The server had an error'), L::ServerError, nil],
    [:openai, 503, openai_error('Service unavailable'), L::ServiceUnavailableError, nil],
    [:openrouter, 402, openai_error('Insufficient credits'), L::InsufficientQuotaError, nil],
    [:anthropic, 529, anthropic_error('overloaded_error', 'Overloaded'), L::OverloadedError, 'overloaded_error'],
    [:anthropic, 400, anthropic_error('invalid_request_error', 'prompt is too long: 210000 tokens > 200000 maximum'),
     L::ContextLengthExceededError, 'invalid_request_error'],
    [:anthropic, 400, anthropic_error('billing_error', 'Your credit balance is too low'),
     L::InsufficientQuotaError, 'billing_error'],
    [:anthropic, 403, anthropic_error('permission_error', 'Not allowed'), L::AuthenticationError,
     'permission_error'],
    [:anthropic, 404, anthropic_error('not_found_error', 'model: claude-9'), L::ResourceNotFoundError,
     'not_found_error'],
    [:anthropic, 429, anthropic_error('rate_limit_error', 'Number of requests exceeded'), L::RateLimitError,
     'rate_limit_error'],
    [:google, 429, gemini_error(429, 'RESOURCE_EXHAUSTED', 'Quota exceeded for quota metric per minute'),
     L::RateLimitError, 'RESOURCE_EXHAUSTED'],
    [:google, 400, gemini_error(400, 'INVALID_ARGUMENT', 'API key not valid. Please pass a valid API key.'),
     L::AuthenticationError, 'INVALID_ARGUMENT'],
    [:google, 400, gemini_error(400, 'INVALID_ARGUMENT',
                                'The input token count (2000000) exceeds the maximum number of tokens allowed'),
     L::ContextLengthExceededError, 'INVALID_ARGUMENT'],
    [:google, 404, gemini_error(404, 'NOT_FOUND', 'models/gemini-9 is not found for API version v1beta'),
     L::ModelNotFoundError, 'NOT_FOUND'],
    [:google, 503, gemini_error(503, 'UNAVAILABLE', 'The model is overloaded'), L::ServiceUnavailableError,
     'UNAVAILABLE'],
    [:cohere, 401, { message: 'invalid api token' }, L::AuthenticationError, nil],
    [:cohere, 429, { message: 'trial key rate limit' }, L::RateLimitError, nil],
    [:huggingface, 503, { error: 'Model m is currently loading' }, L::ServiceUnavailableError, nil]
  ].freeze
end

# Fixture error bodies, per protocol, and the error each one raises.
class TestErrorMapping < Minitest::Test
  include ErrorMappingSupport

  def raised(slug, status, body, headers: {})
    _, url = ENDPOINTS.fetch(slug)
    stub_request(:post, url).to_return(status: status, body: body.to_json, headers: JSON_HEADERS.merge(headers))
    assert_raises(L::Error) { provider(slug).completion(model: 'm', messages: USER) }
  ensure
    WebMock.reset!
  end

  def test_fixture_bodies_map_to_the_right_class
    CASES.each do |slug, status, body, klass, code|
      error = raised(slug, status, body)
      label = "#{slug} #{status} #{body.to_json}"

      assert_instance_of klass, error, label
      assert_equal [status, slug.to_s, code], [error.status, error.provider, error.code], label
      assert_equal error.failure_category, L::Failure.classify_error(error).category, label
    end
  end

  def test_retry_after_is_read_from_the_headers
    error = raised(:openai, 429, openai_error('slow down'), headers: { 'Retry-After' => '20' })

    assert_in_delta 20.0, error.retry_after
    assert_equal 20_000, L::Failure.retry_after_ms(error)
  end

  def test_the_api_key_is_scrubbed_from_the_message
    key = 'sk-very-secret-key'
    stub_request(:post, ENDPOINTS[:openai].last)
      .to_return(status: 401, body: openai_error("Incorrect API key provided: #{key}").to_json, headers: JSON_HEADERS)
    error = assert_raises(L::AuthenticationError) do
      P::OpenAI.new(api_key: key).completion(model: 'm', messages: USER)
    end

    refute_includes error.message, key
    refute_includes error.provider_message, key
    assert_includes error.message, '[REDACTED:credential]'
  end

  def test_redact_error_messages_keeps_status_provider_and_code
    L.configuration.redact_error_messages = true
    body = openai_error('maximum context length exceeded for: my secret prompt', code: 'context_length_exceeded')
    error = raised(:openai, 400, body)

    assert_instance_of L::ContextLengthExceededError, error
    assert_equal '400 Error: openai context_length_exceeded', error.message
    assert_nil error.provider_message
  ensure
    L.configuration.redact_error_messages = nil
  end

  def test_an_error_keeps_nothing_of_the_request
    stub_request(:post, ENDPOINTS[:openai].last).to_return(status: 500, body: '', headers: JSON_HEADERS)
    error = assert_raises(L::ServerError) do
      provider(:openai).completion(model: 'm', messages: [{ role: 'user', content: 'my secret prompt' }])
    end

    kept = error.instance_variables.map { |v| error.instance_variable_get(v).to_s }.join("\n")
    refute_match(/my secret prompt|Bearer/, kept)
    assert_nil error.cause
  end

  def test_transport_errors_name_the_provider
    stub_request(:post, ENDPOINTS[:openai].last).to_timeout
    error = assert_raises(L::TimeoutError) { provider(:openai).completion(model: 'm', messages: USER) }

    assert_equal 'openai', error.provider
  end

  def test_a_mid_stream_error_event_maps_by_its_type
    anthropic = provider(:anthropic)
    protocol = anthropic.protocol_for('m', operation: :stream)
    error = anthropic.send(:stream_error, protocol, { 'type' => 'overloaded_error', 'message' => 'Overloaded' })

    assert_instance_of L::OverloadedError, error
    assert_equal ['anthropic', 'overloaded_error', 'Stream error: Overloaded'],
                 [error.provider, error.code, error.message]
    context = anthropic.send(:stream_error, protocol, { 'message' => 'prompt is too long' })
    assert_instance_of L::ContextLengthExceededError, context
  end
end

# The options each protocol refuses before sending, and the ones it lowers.
class TestUnsupportedOptions < Minitest::Test
  include ErrorMappingSupport

  REJECTED = {
    openai: { system: 'be brief' },
    anthropic: { seed: 1 },
    google: { frequency_penalty: 0.5 },
    cohere: { system: 'be brief' },
    huggingface: { tools: [{ name: 'x' }] }
  }.freeze

  def test_each_protocol_refuses_an_option_it_cannot_carry_before_sending
    REJECTED.each do |slug, option|
      error = assert_raises(L::UnsupportedParameterError, slug) do
        provider(slug).completion(model: 'm', messages: USER, **option)
      end

      assert_equal option.keys.first.to_s, error.parameter, slug
      assert_equal slug.to_s, error.provider, slug
    end
    assert_not_requested :any, /.*/
  end

  def test_gemini_refuses_every_option_it_would_drop
    %i[tool_choice system seed safety_settings].each do |key|
      error = assert_raises(L::UnsupportedParameterError) do
        provider(:google).completion(model: 'm', messages: USER, key => 'x')
      end
      assert_equal key.to_s, error.parameter
    end
  end

  def sent_body(slug, **options)
    _, url = ENDPOINTS.fetch(slug)
    body = nil
    stub_request(:post, url).to_return do |request|
      body = JSON.parse(request.body)
      { status: 500, body: '{}', headers: JSON_HEADERS }
    end
    assert_raises(L::ServerError) { provider(slug).completion(model: 'm', messages: USER, **options) }
    body
  end

  def test_stop_is_lowered_where_the_api_has_a_field_for_it
    assert_equal ['END'], sent_body(:anthropic, stop: 'END')['stop_sequences']
    assert_equal ['END'], sent_body(:google, stop: ['END']).dig('generationConfig', 'stopSequences')
    cohere = sent_body(:cohere, stop: ['END'], top_p: 0.5, top_k: 3)
    assert_equal [['END'], 0.5, 3], cohere.values_at('stop_sequences', 'p', 'k')
    refute(%w[stop top_p top_k].any? { |k| cohere.key?(k) })
  end

  def test_with_system_on_hash_messages_sends_a_system_message
    reply = { choices: [{ message: { role: 'assistant', content: 'ok' } }] }.to_json
    stub_request(:post, ENDPOINTS[:openai].last).to_return(status: 200, body: reply, headers: JSON_HEADERS)
    L::Client.new(:openai, api_key: 'k').with_system('be brief').completion(model: 'm', messages: USER)

    assert_requested(:post, ENDPOINTS[:openai].last) { |req| system_message_only?(JSON.parse(req.body)) }
  end

  def system_message_only?(body)
    !body.key?('system') && body['messages'].first == { 'role' => 'system', 'content' => 'be brief' }
  end

  def test_anthropic_hoists_every_leading_system_hash
    messages = [{ role: 'system', content: 'one' }, { role: 'system', content: 'two' }, *USER]
    body = L::Protocols::AnthropicMessages.new.render_chat(L::CompletionRequest.from_options(model: 'm',
                                                                                             messages: messages))

    assert_equal [{ 'type' => 'text', 'text' => 'one' }, { 'type' => 'text', 'text' => 'two' }], body['system']
    assert_equal 1, body['messages'].size
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
