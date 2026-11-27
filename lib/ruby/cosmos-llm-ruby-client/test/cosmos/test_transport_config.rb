# frozen_string_literal: true

require 'test_helper'
require 'webmock/minitest'

# Transport settings from global configuration, clients and providers.
class TestTransportConfig < Minitest::Test
  def teardown
    Cosmos::Llm.configuration.transport = nil
    super
  end

  # --- configuration plumbing ------------------------------------------

  def test_client_options_reach_the_provider_and_not_its_constructor
    llm = Cosmos::Llm::Client.new(:openai, api_key: 'k', max_retries: 0, timeout: 12)
    settings = llm.provider.transport

    assert_equal [1, 12], [settings.retry_policy.max_attempts, settings.timeout]
    assert_equal settings, llm.provider.conn.settings
  end

  def test_client_overrides_survive_with_provider_and_clone_with
    llm = Cosmos::Llm::Client.new(:openai, api_key: 'k').with_transport(timeout: 9)
    assert_equal 9, llm.with_provider(:groq).provider.transport.timeout
    assert_equal 9, llm.clone_with(model: 'x').provider.transport.timeout
    assert_raises(ArgumentError) { llm.with_transport(retries: 1) }
  end

  def test_global_configuration_is_the_default
    Cosmos::Llm.configuration.transport = { open_timeout: 3, retry_policy: false }
    settings = Cosmos::Llm::Providers::OpenAI.new(api_key: 'k').conn.settings

    assert_equal [3, 1], [settings.open_timeout, settings.retry_policy.max_attempts]
  end

  def test_provider_overrides_layer_on_the_global_configuration
    Cosmos::Llm.configuration.transport = { open_timeout: 3, retry_policy: false }
    provider = Cosmos::Llm::Providers::OpenAI.new(api_key: 'k')
    provider.transport = { max_retries: 2 }
    settings = provider.conn.settings

    assert_equal [3, 3], [settings.retry_policy.max_attempts, settings.open_timeout]
  end

  def test_provider_raises_its_status_error_after_retries
    stub_request(:post, 'https://api.openai.com/v1/chat/completions')
      .to_return(status: 429, body: { error: { message: 'slow down' } }.to_json,
                 headers: { 'Content-Type' => 'application/json' })
    provider = Cosmos::Llm::Providers::OpenAI.new(api_key: 'k')

    error = assert_raises(Cosmos::Llm::RateLimitError) { provider.completion(model: 'm', messages: []) }

    assert_includes error.message, 'slow down'
    assert_requested :post, 'https://api.openai.com/v1/chat/completions', times: 3
  end
end
