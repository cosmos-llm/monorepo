# frozen_string_literal: true

require 'test_helper'
require 'webmock/minitest'

# One smoke test per provider: the URL, the headers and the protocol. The
# wire formats themselves are covered once per protocol in test_protocols.rb,
# which is what lets each provider file stay a few declarations.
class TestProviderSmoke < Minitest::Test
  P = Cosmos::Llm::Providers
  PR = Cosmos::Llm::Protocols

  BEARER = { 'Authorization' => 'Bearer k' }.freeze

  # slug => [constructor options, model, URL, headers, protocol]
  CASES = {
    openai: [{}, 'm', 'https://api.openai.com/v1/chat/completions', BEARER, PR::ChatCompletions],
    groq: [{}, 'm', 'https://api.groq.com/openai/v1/chat/completions', BEARER, PR::ChatCompletions],
    deepseek: [{}, 'm', 'https://api.deepseek.com/chat/completions', BEARER, PR::ChatCompletions],
    fireworks: [{}, 'm', 'https://api.fireworks.ai/inference/v1/chat/completions', BEARER, PR::ChatCompletions],
    together: [{}, 'm', 'https://api.together.xyz/v1/chat/completions', BEARER, PR::ChatCompletions],
    xai: [{}, 'm', 'https://api.x.ai/v1/chat/completions', BEARER, PR::ChatCompletions],
    perplexity: [{}, 'm', 'https://api.perplexity.ai/chat/completions', BEARER, PR::ChatCompletions],
    mistral: [{}, 'm', 'https://api.mistral.ai/v1/chat/completions', BEARER, PR::ChatCompletions],
    opencode: [{}, 'm', 'https://opencode.ai/zen/v1/chat/completions', BEARER, PR::ChatCompletions],
    openrouter: [{}, 'm', 'https://openrouter.ai/api/v1/chat/completions', BEARER, PR::ChatCompletions],
    isoquant: [{}, 'm', 'https://api.isoquant.ai/v1/chat/completions', BEARER, PR::ChatCompletions],
    azureopenai: [{ resource_name: 'res' }, 'm',
                  'https://res.openai.azure.com/openai/deployments/m/chat/completions?api-version=2024-02-01',
                  { 'api-key' => 'k' }, PR::ChatCompletions],
    anthropic: [{}, 'm', 'https://api.anthropic.com/v1/messages',
                { 'x-api-key' => 'k', 'anthropic-version' => '2023-06-01' }, PR::AnthropicMessages],
    google: [{}, 'm', 'https://generativelanguage.googleapis.com/v1beta/models/m:generateContent?key=k', {},
             PR::Gemini],
    cohere: [{}, 'm', 'https://api.cohere.ai/v2/chat', BEARER, PR::CohereChat],
    huggingface: [{}, 'm', 'https://api-inference.huggingface.co/models/m', BEARER, PR::HuggingfaceInference],
    openai_compatible: [{ base_url: 'http://gw.test:8000/v1' }, 'm', 'http://gw.test:8000/v1/chat/completions',
                        BEARER, PR::ChatCompletions],
    ollama: [{}, 'm', 'http://localhost:11434/v1/chat/completions', BEARER, PR::ChatCompletions],
    cloudflare: [{ account_id: 'acct' }, 'm', 'https://api.cloudflare.com/client/v4/accounts/acct/ai/v1/chat/completions',
                 BEARER, PR::WorkersAi]
  }.freeze

  def setup
    WebMock.disable_net_connect!
  end

  def teardown
    WebMock.reset!
  end

  CASES.each do |slug, (options, model, url, headers, protocol)|
    define_method("test_#{slug}_url_headers_and_protocol") do
      klass = P.provider_class_for(slug)
      provider = klass.new(api_key: 'k', **options)
      stub_request(:post, url).to_return(status: 200, body: '{}', headers: { 'Content-Type' => 'application/json' })

      provider.completion(model: model, messages: [{ role: 'user', content: 'hi' }])

      headers.empty? ? assert_requested(:post, url) : assert_requested(:post, url, headers: headers)
      assert_equal protocol, klass.protocol_class
      assert_kind_of Cosmos::Llm::Provider, provider
    end
  end

  # +:scripted+ makes no requests; test_scripted.rb covers it.
  def test_every_registered_provider_has_a_smoke_test
    assert_equal (P.registry.keys - [:scripted]).sort, CASES.keys.sort
  end

  def test_a_rejected_option_raises_before_any_request
    provider = P::Google.new(api_key: 'k')

    error = assert_raises(Cosmos::Llm::UnsupportedParameterError) do
      provider.completion(model: 'm', messages: [{ role: 'user', content: 'hi' }], tool_choice: 'x')
    end
    assert_equal 'tool_choice', error.parameter
    assert_not_requested :any, /.*/
  end

  def test_a_missing_operation_names_the_provider
    error = assert_raises(Cosmos::Llm::UnsupportedOperationError) do
      P::Isoquant.new(api_key: 'k').embedding(model: 'm', input: 'x')
    end

    assert_match(/isoquant does not support embed/, error.message)
  end

  def test_completion_takes_a_completion_request
    stub_request(:post, 'https://api.groq.com/openai/v1/chat/completions')
      .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                 body: { 'choices' => [{ 'message' => { 'content' => 'ok' } }] }.to_json)
    request = Cosmos::Llm::CompletionRequest.new(model: 'm', messages: [Cosmos::Llm::Message.user('hi')])

    assert_equal 'ok', P::Groq.new(api_key: 'k').completion(request).text
    assert_requested(:post, 'https://api.groq.com/openai/v1/chat/completions',
                     body: { 'model' => 'm', 'messages' => [{ 'role' => 'user', 'content' => 'hi' }] })
  end

  def test_a_provider_does_not_mutate_the_callers_options
    stub_request(:post, /openai\.azure\.com/).to_return(status: 200, body: '{}',
                                                        headers: { 'Content-Type' => 'application/json' })
    options = { model: 'm', messages: [] }
    P::AzureOpenai.new(api_key: 'k', resource_name: 'res').completion(options)

    assert_equal({ model: 'm', messages: [] }, options)
  end
end

# A new OpenAI-compatible provider is a handful of declarations and a
# register call.
class TestProviderRegistry < Minitest::Test
  class Acme < Cosmos::Llm::Provider
    BASE_URL = 'https://api.acme.test/v1'

    api_key_env 'ACME_API_KEY'
    protocol :chat_completions, Cosmos::Llm::Protocols::ChatCompletions
  end

  def setup
    WebMock.disable_net_connect!
    Cosmos::Llm::Providers.register(:acme, Acme, aliases: [:acme_ai])
  end

  def teardown
    WebMock.reset!
    Cosmos::Llm::Providers.registry.delete(:acme)
    Cosmos::Llm::Providers.registry_aliases.delete(:acme_ai)
    Cosmos::Llm::Providers.instance_variable_set(:@providers, nil)
  end

  def test_a_registered_provider_works_through_the_client
    stub_request(:post, 'https://api.acme.test/v1/chat/completions')
      .with(headers: { 'Authorization' => 'Bearer k' })
      .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                 body: { 'choices' => [{ 'message' => { 'content' => 'hello' } }] }.to_json)

    client = Cosmos::Llm::Client.new(:acme, api_key: 'k', model: 'acme-1')

    assert_equal 'hello', client.complete('hi')
    assert Acme.stream?
    assert Acme.renders_messages?
  end

  def test_lookup_listing_and_aliases
    assert_equal Acme, Cosmos::Llm::Providers.provider_class_for(:acme)
    assert_equal Acme, Cosmos::Llm::Providers.provider_class_for('acme_ai')
    assert_includes Cosmos::Llm::Providers.providers, :acme
    refute_includes Cosmos::Llm::Providers.providers, :acme_ai
  end

  def test_the_key_comes_from_the_declared_env_variable
    ENV['ACME_API_KEY'] = 'from-env'

    assert_equal 'from-env', Acme.new.api_key
  ensure
    ENV.delete('ACME_API_KEY')
  end

  def test_existing_aliases_still_resolve
    assert_equal Cosmos::Llm::Providers::AzureOpenai, Cosmos::Llm::Providers.provider_class_for(:azure_openai)
    assert_equal Cosmos::Llm::Providers::Anthropic, Cosmos::Llm::Providers.provider_class_for(:claude)
  end
end
