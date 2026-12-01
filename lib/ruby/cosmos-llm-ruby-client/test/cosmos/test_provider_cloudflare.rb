# frozen_string_literal: true

require 'minitest/autorun'
require 'webmock/minitest'
require 'cosmos/llm'
require 'cosmos/llm/providers'

Cosmos::Llm.configuration.clear

class TestProviderCloudflare < Minitest::Test
  ACCOUNT = 'acct123'
  ROOT = "https://api.cloudflare.com/client/v4/accounts/#{ACCOUNT}/ai".freeze
  CHAT_MODEL = '@cf/meta/llama-3.3-70b-instruct-fp8-fast'
  JSON_HEADERS = { 'Content-Type' => 'application/json' }.freeze

  CLAIRIC_RESPONSE = {
    model: 'clairic-27b',
    answers: {
      total: { type: 'number', value: 1234.5, confidence: 0.97, span: [27, 36] },
      due: { type: 'date', value: nil, guess: '2026-03-03', confidence: 0.41, p_null: 0.6 },
      vendor: { type: 'text', value: 'Acme', span: [0, 4], decoder: 'native_source_scalar_v1' }
    },
    truncated: false,
    usage: { state_tokens: 20, schema_tokens: 30, input_tokens: 120, output_tokens: 9, passes: 2 }
  }.freeze

  def setup
    WebMock.disable_net_connect!
    @provider = Cosmos::Llm::Providers::Cloudflare.new(api_key: 'cf_token', account_id: ACCOUNT)
  end

  def teardown
    WebMock.reset!
  end

  def stub_run(body: CLAIRIC_RESPONSE, status: 200, model: '@cf/cloudflare/clairic')
    stub_request(:post, "#{ROOT}/run/#{model}")
      .with(headers: { 'Authorization' => 'Bearer cf_token' })
      .to_return(status: status, body: body.to_json, headers: JSON_HEADERS)
  end

  def test_registered
    assert_equal Cosmos::Llm::Providers::Cloudflare, Cosmos::Llm::Providers.provider_class_for(:cloudflare)
    assert_equal Cosmos::Llm::Providers::Cloudflare, Cosmos::Llm::Providers.provider_class_for(:workers_ai)
    assert_includes Cosmos::Llm::Providers.available_providers, 'cloudflare'
  end

  def test_account_and_token_from_env
    ENV['CLOUDFLARE_ACCOUNT_ID'] = 'env_acct'
    ENV['CLOUDFLARE_AUTH_TOKEN'] = 'env_token'
    provider = Cosmos::Llm::Providers::Cloudflare.new

    assert_equal 'env_token', provider.default_api_key
    assert_equal 'https://api.cloudflare.com/client/v4/accounts/env_acct/ai/v1', provider.base_url
  ensure
    ENV.delete('CLOUDFLARE_ACCOUNT_ID')
    ENV.delete('CLOUDFLARE_AUTH_TOKEN')
  end

  def test_missing_account_raises_configuration_error
    provider = Cosmos::Llm::Providers::Cloudflare.new(api_key: 'k')

    assert_raises(Cosmos::Llm::ConfigurationError) { provider.extract(state: 'x', fields: { a: { type: 'text' } }) }
  end

  def test_extract
    stub = stub_run.with(body: {
                           model: 'clairic', state: 'Acme invoice, total due $1,234.50',
                           fields: { total: { type: 'number', decimals: 2 }, due: { type: 'date' },
                                     vendor: { type: 'text' } },
                           reference_date: '2026-01-01'
                         })

    x = @provider.extract(state: 'Acme invoice, total due $1,234.50', reference_date: Date.new(2026, 1, 1),
                          fields: { total: { type: 'number', decimals: 2 }, due: { type: :date },
                                    vendor: { type: 'text' } })

    assert_requested stub
    assert_instance_of Cosmos::Llm::Extraction, x
    assert_equal 'clairic-27b', x.model
    assert_equal 'cloudflare', x.provider
    assert_in_delta 1234.5, x[:total]
    assert_nil x['due']
    assert_equal '2026-03-03', x.answer(:due).guess
    assert_equal [0, 4], x.answer(:vendor).span
    assert_equal 'native_source_scalar_v1', x.answer(:vendor).raw['decoder']
    assert_equal({ 'total' => 1234.5, 'due' => nil, 'vendor' => 'Acme' }, x.values)
    assert_equal 120, x.tokens
    assert_equal 9, x.usage.completion_tokens
    refute x.truncated?
  end

  def test_extract_unwraps_cloudflare_envelope
    stub_run(body: { result: CLAIRIC_RESPONSE, success: true, errors: [], messages: [] })

    assert_equal 'Acme', @provider.extract(state: 'Acme', fields: { vendor: { type: 'text' } })[:vendor]
  end

  def test_extract_with_full_model_id
    stub_run

    @provider.extract(state: 'Acme', model: '@cf/cloudflare/clairic', fields: { vendor: { type: 'text' } })
  end

  def test_extract_validates_arguments
    assert_raises(ArgumentError) { @provider.extract(state: 'x', fields: {}) }
    assert_raises(ArgumentError) { @provider.extract(fields: { a: { type: 'text' } }) }
  end

  def test_extract_with_image_only
    stub_run.with(body: hash_including('images' => ['data:image/png;base64,AAAA']))

    @provider.extract(images: ['data:image/png;base64,AAAA'], fields: { vendor: { type: 'text' } })
  end

  def test_extract_error_reads_cloudflare_errors
    stub_run(status: 400, body: { success: false, errors: [{ code: 5006, message: 'fields.a: unknown key "foo"' }] })

    error = assert_raises(Cosmos::Llm::InvalidRequestError) do
      @provider.extract(state: 'x', fields: { a: { type: 'text', foo: 1 } })
    end
    assert_includes error.message, 'unknown key "foo"'
    assert_equal 'cloudflare', error.provider.to_s
  end

  def test_extract_auth_error
    stub_run(status: 401, body: { success: false, errors: [{ code: 10_000, message: 'Authentication error' }] })

    assert_raises(Cosmos::Llm::AuthenticationError) { @provider.extract(state: 'x', fields: { a: { type: 'text' } }) }
  end

  def test_completion_uses_openai_compatible_endpoint
    stub_request(:post, "#{ROOT}/v1/chat/completions")
      .with(headers: { 'Authorization' => 'Bearer cf_token' }, body: hash_including('model' => CHAT_MODEL))
      .to_return(status: 200, headers: JSON_HEADERS,
                 body: { choices: [{ message: { role: 'assistant', content: 'Hi there' } }] }.to_json)

    response = @provider.completion(model: CHAT_MODEL, messages: [{ role: 'user', content: 'Hi' }])

    assert_equal 'Hi there', response.choices.first.to_s
  end

  def test_embedding
    stub_request(:post, "#{ROOT}/v1/embeddings")
      .to_return(status: 200, headers: JSON_HEADERS,
                 body: { data: [{ index: 0, embedding: [0.1, 0.2] }] }.to_json)

    assert_equal [0.1, 0.2], @provider.embedding(model: '@cf/baai/bge-m3', input: 'hi').embedding
  end

  def test_models_not_supported
    assert_raises(Cosmos::Llm::UnsupportedOperationError) { @provider.models }
  end

  def test_gateway_base_url
    gateway = 'https://gateway.ai.cloudflare.com/v1/acct123/my-gw/workers-ai/v1'
    provider = Cosmos::Llm::Providers::Cloudflare.new(api_key: 'cf_token', base_url: gateway)
    stub_request(:post, 'https://gateway.ai.cloudflare.com/v1/acct123/my-gw/workers-ai/run/@cf/cloudflare/clairic')
      .to_return(status: 200, body: CLAIRIC_RESPONSE.to_json, headers: JSON_HEADERS)

    assert_equal 'Acme', provider.extract(state: 'Acme', fields: { vendor: { type: 'text' } })[:vendor]
  end

  def test_client_extract
    stub_run
    client = Cosmos::Llm::Client.new(:cloudflare, api_key: 'cf_token', account_id: ACCOUNT)

    assert_in_delta 1234.5, client.extract(state: 'x', fields: { total: { type: 'number' } })[:total]
  end

  def test_client_extract_unsupported_provider
    client = Cosmos::Llm::Client.new(:openai, api_key: 'k')

    assert_raises(Cosmos::Llm::UnsupportedOperationError) { client.extract(state: 'x', fields: { a: { type: 'text' } }) }
  end

  def test_extraction_round_trips_through_hash
    stub_run
    x = @provider.extract(state: 'x', fields: { total: { type: 'number' } })

    assert_equal x, Cosmos::Llm::Extraction.from_h(JSON.parse(x.to_h.to_json))
  end
end
