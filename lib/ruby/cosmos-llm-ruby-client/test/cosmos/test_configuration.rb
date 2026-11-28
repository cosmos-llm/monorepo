# frozen_string_literal: true

require_relative '../test_helper'
require 'minitest/autorun'
require 'mocha/minitest'
require 'cosmos/llm/configuration'
require 'cosmos/llm/providers'

class TestConfiguration < Minitest::Test
  def setup
    @config = Cosmos::Llm::Configuration.new
  end

  def test_initialize_sets_default_provider
    assert_equal 'openai', @config.default_provider
  end

  def test_initialize_creates_empty_providers_hash
    assert_instance_of Hash, @config.providers
    assert_empty @config.providers
  end

  def test_initialize_loads_from_env
    old_env = ENV['CLLM__OPENAI__API_KEY']
    ENV['CLLM__OPENAI__API_KEY'] = 'test_key'

    config = Cosmos::Llm::Configuration.new
    assert_equal 'test_key', config.openai.api_key

    ENV['CLLM__OPENAI__API_KEY'] = old_env
  end

  def test_clear_resets_providers_and_default_provider
    @config.openai = { api_key: 'test' }
    @config.default_provider = 'anthropic'

    @config.clear

    assert_empty @config.providers
    assert_equal 'openai', @config.default_provider
  end

  def test_clear_reloads_from_env
    old_env = ENV['CLLM__ANTHROPIC__API_KEY']
    ENV['CLLM__ANTHROPIC__API_KEY'] = 'env_key'

    @config.clear

    assert_equal 'env_key', @config.anthropic.api_key

    ENV['CLLM__ANTHROPIC__API_KEY'] = old_env
  end

  def test_load_from_env_parses_dllm_variables
    old_env = {}
    %w[CLLM__OPENAI__API_KEY CLLM__ANTHROPIC__MODEL CLLM__GOOGLE__API_KEY].each do |key|
      old_env[key] = ENV[key]
    end

    ENV['CLLM__OPENAI__API_KEY'] = 'openai_key'
    ENV['CLLM__ANTHROPIC__MODEL'] = 'claude-3'
    ENV['CLLM__GOOGLE__API_KEY'] = 'google_key'

    config = Cosmos::Llm::Configuration.new

    assert_equal 'openai_key', config.openai.api_key
    assert_equal 'claude-3', config.anthropic.model
    assert_equal 'google_key', config.google.api_key

    old_env.each { |key, value| ENV[key] = value }
  end

  def with_env(vars)
    old = vars.keys.to_h { |k| [k, ENV[k]] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    old.each { |k, v| ENV[k] = v }
  end

  def test_load_from_env_ignores_blank_values
    with_env('CLLM__OPENAI__API_KEY' => '  ') do
      assert_nil Cosmos::Llm::Configuration.new.openai.api_key
    end
  end

  def test_load_from_env_accepts_legacy_prefix_with_warning
    Cosmos::Llm::Configuration.legacy_env_warned = false
    with_env('DLLM__OPENAI__API_KEY' => 'legacy_key', 'DLLM__OPENAI__MODEL' => 'gpt-x') do
      config = nil
      _, err = capture_io { config = Cosmos::Llm::Configuration.new }

      assert_equal 'legacy_key', config.openai.api_key
      assert_equal 'gpt-x', config.openai.model
      assert_match(/DLLM__ environment prefix is deprecated/, err)
    end
  end

  def test_legacy_prefix_warns_only_once
    Cosmos::Llm::Configuration.legacy_env_warned = false
    with_env('DLLM__OPENAI__API_KEY' => 'legacy_key') do
      _, first = capture_io { Cosmos::Llm::Configuration.new }
      _, second = capture_io { Cosmos::Llm::Configuration.new }

      refute_empty first
      assert_empty second
    end
  end

  def test_current_prefix_wins_over_legacy_prefix
    Cosmos::Llm::Configuration.legacy_env_warned = true
    with_env('CLLM__OPENAI__API_KEY' => 'current', 'DLLM__OPENAI__API_KEY' => 'legacy') do
      assert_equal 'current', Cosmos::Llm::Configuration.new.openai.api_key
    end
  end

  def test_load_from_env_handles_malformed_variables
    old_env = ENV['CLLM__MALFORMED']
    ENV['CLLM__MALFORMED'] = 'should_be_ignored'

    config = Cosmos::Llm::Configuration.new

    # Ignored: it has no setting part, and names no provider
    assert_raises(Cosmos::Llm::ConfigurationError) { config.malformed }

    ENV['CLLM__MALFORMED'] = old_env
  end

  def test_load_from_datasette_with_existing_file
    fake_config_data = { 'openai' => 'fake_api_key', 'anthropic' => 'anthropic_key' }

    File.stubs(:exist?).returns(true)
    File.stubs(:read).returns(fake_config_data.to_json)
    JSON.stubs(:parse).returns(fake_config_data)

    Cosmos::Llm::Providers.stubs(:providers).returns(%i[openai anthropic])

    @config.load_from_datasette

    assert_equal 'fake_api_key', @config.openai.api_key
    assert_equal 'anthropic_key', @config.anthropic.api_key
  end

  def test_load_from_datasette_with_missing_file
    File.stubs(:exist?).returns(false)

    @config.load_from_datasette

    # Should not raise error and should not modify config
    assert_nil @config.openai.api_key
  end

  def test_load_from_datasette_with_invalid_json
    File.stubs(:exist?).returns(true)
    File.stubs(:read).returns('invalid json')
    JSON.stubs(:parse).raises(JSON::ParserError.new('invalid'))

    assert_output(nil, /Error parsing Datasette LLM configuration file/) do
      @config.load_from_datasette
    end
  end

  def test_load_from_datasette_with_file_error
    File.stubs(:exist?).returns(true)
    File.stubs(:read).raises(Errno::EACCES.new('permission denied'))

    assert_output(nil, /Error loading Datasette LLM configuration/) do
      @config.load_from_datasette
    end
  end

  def test_load_from_datasette_ignores_missing_providers
    fake_config_data = { 'nonexistent' => 'key' }

    File.stubs(:exist?).returns(true)
    File.stubs(:read).returns(fake_config_data.to_json)
    JSON.stubs(:parse).returns(fake_config_data)

    Cosmos::Llm::Providers.stubs(:providers).returns(%i[openai anthropic])

    @config.load_from_datasette

    # Should not set anything since 'nonexistent' is not in providers list
    assert_nil @config.openai.api_key
  end

  def test_method_missing_getter_creates_provider_config
    config = @config.openai

    assert_instance_of Cosmos::Llm::ProviderSettings, config
    assert_equal config, @config.providers[:openai]
  end

  def test_method_missing_getter_returns_existing_config
    @config.openai.api_key = 'existing'

    config = @config.openai

    assert_equal 'existing', config.api_key
  end

  def test_method_missing_setter_with_hash_merges_values
    @config.openai = { api_key: 'test_key', model: 'gpt-4' }

    assert_equal 'test_key', @config.openai.api_key
    assert_equal 'gpt-4', @config.openai.model
  end

  def test_method_missing_setter_with_hash_preserves_existing_values
    @config.openai.api_key = 'existing_key'
    @config.openai = { model: 'gpt-4' }

    assert_equal 'existing_key', @config.openai.api_key
    assert_equal 'gpt-4', @config.openai.model
  end

  def test_method_missing_setter_with_object_merges_its_hash
    @config.openai = OpenStruct.new(api_key: 'custom_key', organization: 'org-1')

    assert_equal 'custom_key', @config.openai.api_key
    assert_equal 'org-1', @config.openai.organization
  end

  def test_setter_with_an_unknown_option_raises
    assert_raises(Cosmos::Llm::ConfigurationError) { @config.openai = OpenStruct.new(custom_field: 'value') }
  end

  def test_method_missing_setter_creates_provider_if_not_exists
    @config.openai = { api_key: 'test' }

    assert @config.providers.key?(:openai)
    assert_equal 'test', @config.openai.api_key
  end

  def test_respond_to_missing_knows_provider_keys_only
    assert @config.respond_to?(:openai)
    assert @config.respond_to?(:openai=)
    refute @config.respond_to?(:nonexistent_method)
    refute @config.respond_to?(:another=)
  end

  def test_default_provider_accessor
    @config.default_provider = 'anthropic'
    assert_equal 'anthropic', @config.default_provider
  end

  def test_providers_reader_returns_hash
    assert_instance_of Hash, @config.providers

    @config.openai.api_key = 'test'
    assert_equal 'test', @config.providers[:openai].api_key
  end

  def test_configuration_isolation
    config1 = Cosmos::Llm::Configuration.new
    config2 = Cosmos::Llm::Configuration.new

    config1.openai = { api_key: 'key1' }
    config2.openai = { api_key: 'key2' }

    assert_equal 'key1', config1.openai.api_key
    assert_equal 'key2', config2.openai.api_key
  end

  def test_unknown_provider_names_raise
    error = assert_raises(Cosmos::Llm::ConfigurationError) { @config.opneai.api_key = 'x' }
    assert_match(/unknown provider "opneai"/, error.message)
    assert_match(/openai/, error.message)
    assert_raises(Cosmos::Llm::ConfigurationError) { @config.test_provider = { api_key: 'test' } }
  end

  def test_unknown_provider_option_raises
    error = assert_raises(Cosmos::Llm::ConfigurationError) { @config.openai.api_kye = 'x' }
    assert_match(/unknown openai option "api_kye"/, error.message)
    assert_raises(Cosmos::Llm::ConfigurationError) { @config.openai = { modle: 'gpt-4o' } }
  end

  def test_provider_config_persistence
    @config.openai.api_key = 'persistent_key'
    @config.openai.model = 'gpt-4'

    # Access again to ensure persistence
    assert_equal 'persistent_key', @config.openai.api_key
    assert_equal 'gpt-4', @config.openai.model
  end
end
