# frozen_string_literal: true

require 'test_helper'
require 'webmock/minitest'

module CustomEndpointHelpers
  P = Cosmos::Llm::Providers
  JSON_HEADERS = { 'Content-Type' => 'application/json' }.freeze
  GATEWAY = 'http://gw.test:8000/v1'

  def setup
    WebMock.disable_net_connect!
    @registry = Cosmos::Llm.model_registry
  end

  def teardown
    WebMock.reset!
    Cosmos::Llm.model_registry = @registry
    Cosmos::Llm.configuration.clear
  end

  def stub_json(url, body, method: :post)
    stub_request(method, url).to_return(status: 200, headers: JSON_HEADERS, body: body.to_json)
  end

  def chat_body(text = 'ok') = { model: 'm', choices: [{ message: { role: 'assistant', content: text } }] }

  def user(text = 'hi') = [Cosmos::Llm::Message.user(text)]
end

# The +:openai_compatible+ and +:ollama+ providers.
class TestOpenAICompatible < Minitest::Test
  include CustomEndpointHelpers

  def gateway(**options) = Cosmos::Llm.new(:openai_compatible, base_url: GATEWAY, model: 'm', **options)

  def test_chat_against_a_gateway
    stub_json("#{GATEWAY}/chat/completions", chat_body('hello'))

    assert_equal 'hello', gateway.reply(messages: user).text
  end

  def test_stream_against_a_gateway
    events = [{ choices: [{ delta: { content: 'Hel' } }] }, { choices: [{ delta: { content: 'lo' } }] }]
    sse = events.map { |e| "data: #{JSON.generate(e)}\n\n" }.join << "data: [DONE]\n\n"
    stub_request(:post, "#{GATEWAY}/chat/completions")
      .to_return(status: 200, body: sse, headers: { 'Content-Type' => 'text/event-stream' })

    chunks = []
    assert_equal 'Hello', gateway.reply(messages: user) { |c| chunks << c.text }.text
    assert_equal %w[Hel lo], chunks
  end

  def test_embed_against_a_gateway
    stub_json("#{GATEWAY}/embeddings", { data: [{ index: 1, embedding: [2.0] }, { index: 0, embedding: [1.0] }] })

    assert_equal [[1.0], [2.0]], gateway.embedding(%w[a b], model: 'e').vectors
  end

  def test_no_key_sends_no_authorization_and_extra_headers_are_sent
    stub_json("#{GATEWAY}/chat/completions", chat_body)

    gateway(headers: { 'X-Team' => 'search' }).reply(messages: user)
    gateway(api_key: 'k').reply(messages: user)

    assert_requested(:post, "#{GATEWAY}/chat/completions", times: 1, headers: { 'X-Team' => 'search' }) do |req|
      !req.headers.key?('Authorization')
    end
    assert_requested(:post, "#{GATEWAY}/chat/completions", headers: { 'Authorization' => 'Bearer k' })
  end

  def test_stream_usage_can_be_turned_off
    stub = stub_request(:post, "#{GATEWAY}/chat/completions")
           .with { |req| !JSON.parse(req.body).key?('stream_options') }
           .to_return(status: 200, body: "data: [DONE]\n\n", headers: { 'Content-Type' => 'text/event-stream' })

    gateway(stream_usage: false).reply(messages: user) { |_| nil }

    assert_requested stub
  end

  def test_a_base_url_is_required
    error = assert_raises(Cosmos::Llm::ConfigurationError) { Cosmos::Llm.new(:openai_compatible) }

    assert_match(/CLLM__OPENAI_COMPATIBLE__BASE_URL/, error.message)
  end

  def test_the_base_url_and_key_can_come_from_the_environment
    with_env('CLLM__OPENAI_COMPATIBLE__BASE_URL' => GATEWAY, 'CLLM__OPENAI_COMPATIBLE__API_KEY' => 'envkey') do
      stub_json("#{GATEWAY}/chat/completions", chat_body)

      Cosmos::Llm.new(:openai_compatible, model: 'm').reply(messages: user)

      assert_requested(:post, "#{GATEWAY}/chat/completions", headers: { 'Authorization' => 'Bearer envkey' })
    end
  end

  def test_ollama_defaults_to_localhost_and_lists_its_models
    stub_json('http://localhost:11434/v1/chat/completions', chat_body)
    stub_json('http://localhost:11434/v1/models', { data: [{ id: 'llama3.2' }] }, method: :get)

    assert_equal 'ok', Cosmos::Llm.chat(provider: :ollama, model: 'llama3.2').ask('hi').text
    assert_equal ['llama3.2'], Cosmos::Llm.models(:ollama)
    assert_equal [], P::Ollama.models
    assert_equal 'http://other:11434/v1', P::Ollama.new(base_url: 'http://other:11434/v1').base_url
  end

  def local_policy
    Cosmos::Llm::Egress::Policy.allowlist.allow_base_url('http://localhost:11434/v1').allow_model('llama3.2')
  end

  def test_ollama_works_under_an_egress_allowlist
    stub_json('http://localhost:11434/v1/chat/completions', chat_body)

    reply = Cosmos::Llm.new(:ollama, model: 'llama3.2', egress_policy: local_policy).reply(messages: user)

    assert_equal 'ok', reply.text
  end

  # The contrast: a provider with no base URL cannot be allowlisted.
  def test_the_scripted_provider_is_denied_by_the_same_allowlist
    denied = assert_raises(Cosmos::Llm::Egress::DeniedError) do
      Cosmos::Llm.new(:scripted, model: 'llama3.2', egress_policy: local_policy).reply(messages: user)
    end

    assert_equal :base_url_unknown, denied.reason.type
  end

  def test_registered_slugs
    assert_includes P.providers, :openai_compatible
    assert_includes P.providers, :ollama
    refute_includes P.providers, :openaicompatible
    assert_equal P::OpenAICompatible, P.provider_class_for(:openaicompatible)
    assert_equal :ollama, Cosmos::Llm.new(:ollama).provider_slug
  end

  def with_env(vars)
    vars.each { |k, v| ENV[k] = v }
    Cosmos::Llm.configuration.clear
    yield
  ensure
    vars.each_key { |k| ENV.delete(k) }
  end
end

# +base_url:+ and +CLLM__<P>__BASE_URL+ on every provider, and +assume_model_exists+.
class TestCustomEndpoints < Minitest::Test
  include CustomEndpointHelpers

  PROXY = 'http://proxy.test/prefix'

  # Each registered provider, given a base URL with a path, sends to it and keeps the path.
  (Cosmos::Llm::Providers.registry.keys - %i[scripted]).each do |slug|
    define_method("test_#{slug}_base_url_override_reaches_the_request") do
      options = slug == :azureopenai ? { resource_name: 'res' } : {}
      stub_request(:post, %r{\Ahttp://proxy\.test/prefix/}).to_return(status: 200, headers: JSON_HEADERS, body: '{}')

      P.provider_class_for(slug).new(api_key: 'k', **options, base_url: PROXY)
       .completion(model: 'm', messages: [{ role: 'user', content: 'hi' }])

      assert_requested(:post, %r{\Ahttp://proxy\.test/prefix/})
    end
  end

  def test_configured_base_url_beats_the_legacy_env_var_and_an_argument_beats_both
    ENV['ANTHROPIC_BASE_URL'] = 'http://legacy.test'
    assert_equal 'http://legacy.test', P::Anthropic.new(api_key: 'k').base_url

    Cosmos::Llm.configuration.anthropic.base_url = 'http://configured.test'
    assert_equal 'http://configured.test', P::Anthropic.new(api_key: 'k').base_url
    assert_equal 'http://arg.test', P::Anthropic.new(api_key: 'k', base_url: 'http://arg.test').base_url
  ensure
    ENV.delete('ANTHROPIC_BASE_URL')
  end

  def test_cllm_env_sets_the_base_url_of_a_built_in_provider
    ENV['CLLM__OPENAI__BASE_URL'] = 'http://env.test/v1'
    Cosmos::Llm.configuration.clear
    stub_json('http://env.test/v1/chat/completions', chat_body)

    Cosmos::Llm.new(:openai, api_key: 'k', model: 'm').reply(messages: user)

    assert_requested(:post, 'http://env.test/v1/chat/completions')
  ensure
    ENV.delete('CLLM__OPENAI__BASE_URL')
  end

  def test_an_anthropic_gateway_keeps_its_path_prefix
    stub_json('https://gw.example/anthropic/v1/messages', { content: [{ type: 'text', text: 'ok' }] })

    Cosmos::Llm.new(:anthropic, api_key: 'k', base_url: 'https://gw.example/anthropic', model: 'm')
               .reply(messages: user)

    assert_requested(:post, 'https://gw.example/anthropic/v1/messages')
  end

  # --- assume_model_exists ---------------------------------------------------

  def no_schema_registry!
    Cosmos::Llm.model_registry = Cosmos::Llm::ModelRegistry.new(
      [Cosmos::Llm::ModelInfo.new(id: 'no-schema', provider: 'openai', context_window: 8192,
                                  supports_structured_output: false)]
    )
    stub_json('https://api.openai.com/v1/embeddings', { data: [{ index: 0, embedding: [1.0] }] })
  end

  def test_without_assume_model_exists_the_registry_refuses
    no_schema_registry!
    strict = Cosmos::Llm.new(:openai, api_key: 'k', model: 'no-schema')

    refute strict.structured_output?
    assert_raises(Cosmos::Llm::UnsupportedOperationError) { strict.embedding('a') }
  end

  def test_assume_model_exists_skips_registry_refusals
    no_schema_registry!
    trusting = Cosmos::Llm.new(:openai, api_key: 'k', model: 'no-schema', assume_model_exists: true)

    assert trusting.structured_output?
    assert_equal [[1.0]], trusting.embedding('a').vectors
  end

  def test_assume_model_exists_survives_clone_with_and_provider_switch
    client = Cosmos::Llm.new(:openai, api_key: 'k', assume_model_exists: true)

    assert client.assume_model_exists?
    assert_predicate client.provider, :assume_model_exists?
    assert_predicate client.clone_with(provider: :anthropic, api_key: 'k'), :assume_model_exists?
    assert_predicate client.with_provider(:groq).provider, :assume_model_exists?
    refute_predicate Cosmos::Llm.new(:openai, api_key: 'k').provider, :assume_model_exists?
  end

  def test_a_chat_takes_assume_model_exists
    chat = Cosmos::Llm.chat(provider: :ollama, model: 'llama3.2', assume_model_exists: true)

    assert_predicate chat.client, :assume_model_exists?
    assert_predicate chat.with_model('gpt-4o', provider: :openai, api_key: 'k').client, :assume_model_exists?
  end
end
