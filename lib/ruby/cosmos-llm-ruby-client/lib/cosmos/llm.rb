# frozen_string_literal: true

# Main entry point for the Cosmos::Llm module.
#
# This module provides a unified interface for interacting with multiple Large Language Model (LLM)
# providers through a consistent API. It handles configuration management, provider instantiation,
# and offers convenience methods for common LLM operations.
#
# The module uses Zeitwerk for efficient autoloading of its components and maintains a global
# configuration that can be customized through environment variables or programmatic setup.
#
# ## Basic Usage
#
# ```ruby
# require 'cosmos/llm'
#
# # Configure API keys
# Cosmos::Llm.configure do |config|
#   config.openai.api_key = 'your-openai-key'
# end
#
# # Create a client and make a request
# client = Cosmos::Llm.new(:openai, model: 'gpt-4')
# response = client.complete('Hello, world!')
# puts response # => "Hello! How can I help you today?"
# ```
#
# ## Configuration
#
# Configuration can be done via environment variables using the `CLLM__` prefix:
#
# ```bash
# export CLLM__OPENAI__API_KEY=your-key-here
# export CLLM__ANTHROPIC__API_KEY=your-anthropic-key
# ```
#
# Or programmatically:
#
# ```ruby
# Cosmos::Llm.configure do |config|
#   config.openai.api_key = 'your-key'
#   config.anthropic.api_key = 'your-anthropic-key'
#   config.default_provider = 'anthropic'
# end
# ```
#
# ## Supported Providers
#
# - OpenAI (GPT models)
# - Anthropic (Claude models)
# - Google (Gemini models)
# - Cohere
# - Mistral AI
# - Groq
# - Fireworks AI
# - Together AI
# - DeepSeek
# - Isoquant
# - OpenRouter
# - Perplexity
# - xAI
# - Azure OpenAI
#
# @see Cosmos::Llm::Client For the main client interface
# @see Cosmos::Llm::Configuration For configuration options
# @see Cosmos::Llm::Providers For available providers

require 'zeitwerk'
loader = Zeitwerk::Loader.new
loader.tag = File.basename(__FILE__, '.rb')
loader.inflector = Zeitwerk::GemInflector.new(__FILE__)
loader.push_dir("#{File.dirname(__FILE__)}/..")

require 'cosmos/llm/configuration'
require 'cosmos/llm/version'

module Cosmos
  # The Llm module provides a unified interface for Large Language Model operations.
  #
  # This module serves as the main entry point for the Durable LLM gem, offering:
  # - Global configuration management
  # - Provider-agnostic client creation
  # - Convenience methods for common operations
  # - Access to version information
  #
  # The module maintains a singleton configuration instance that can be customized
  # to set API keys, default providers, and other global settings.
  #
  # @example Basic setup and usage
  #   Cosmos::Llm.configure do |config|
  #     config.openai.api_key = 'sk-...'
  #   end
  #
  #   client = Cosmos::Llm.new(:openai)
  #   response = client.complete('Hello!')
  #
  # @see Cosmos::Llm::Client
  # @see Cosmos::Llm::Configuration
  module Llm
    class << self
      # The default configuration, which {.default_context} reads. Built on
      # first use from the config file and the environment.
      #
      # @return [Configuration]
      def configuration = @configuration ||= Configuration.new

      # Replaces the default configuration (nil builds a fresh one on next
      # use).
      #
      # @param config [Configuration, nil]
      attr_writer :configuration

      # @return [Configuration] {.configuration}
      # @see #configuration
      def config
        configuration
      end

      # Creates a new LLM client for the specified provider, in the
      # current context ({.current_context}).
      #
      # @param provider [Symbol, String] The provider name (e.g., :openai, :anthropic)
      # @param options [Hash] Configuration options for the client
      # @option options [String] :model The default model to use
      # @option options [String] :api_key API key for authentication
      # @return [Client] A new client instance
      # @raise [NameError] If the provider is not found
      # @example Create an OpenAI client
      #   client = Cosmos::Llm.new(:openai, api_key: 'sk-...', model: 'gpt-4')
      # @example Create an Anthropic client
      #   client = Cosmos::Llm.new(:anthropic, api_key: 'sk-ant-...')
      def new(provider = nil, options = {})
        Client.new(provider, options)
      end
    end

    # Configures the default settings (+Cosmos::Llm.configuration+). A
    # {ConfigContext} made before keeps the copy it took.
    #
    # @yield [configuration] The configuration instance to modify
    # @yieldparam configuration [Configuration] The global configuration object
    # @return [void]
    # @example Configure API keys
    #   Cosmos::Llm.configure do |config|
    #     config.openai.api_key = 'sk-...'
    #     config.anthropic.api_key = 'sk-ant-...'
    #     config.default_provider = 'openai'
    #   end
    def self.configure
      yield(configuration)
    end

    # One completion, returning its text, in the current context.
    #
    # @param text [String] The input text to complete
    # @param provider [Symbol, nil] defaults to the configured +default_provider+
    # @param model [String, nil] defaults to the provider section's
    #   +model+; one of them is required
    # @param options [Hash] Additional options for the client
    # @return [String] The completion text
    # @raise [ArgumentError] If required parameters are missing
    # @example Quick completion with OpenAI
    #   result = Cosmos::Llm.complete('What is Ruby?', model: 'gpt-4')
    #   puts result
    def self.complete(text, provider: nil, model: nil, **options)
      current_context.complete(text, provider: provider, model: model, **options)
    end

    # Starts a {Chat}, or, given messages, sends one chat completion, in
    # the current context.
    #
    # Without +messages+ it returns a {Chat} on a new client: the
    # conversation object, whose settings stick and whose {Chat#ask} returns
    # a {Message}. With +messages+ it keeps its older behaviour: one
    # request, returning the provider's response object.
    #
    # @param messages [Array<Hash>, nil] Array of message hashes with :role and :content
    # @param provider [Symbol, nil] defaults to the configured +default_provider+
    # @param model [String, nil] defaults to the provider section's
    #   +model+ (one is required with +messages+)
    # @param options [Hash] Additional options for the client and request
    # @return [Chat, Object] a chat, or the chat response object
    # @raise [ArgumentError] If required parameters are missing
    # @example A conversation
    #   chat = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6')
    #   chat.ask('Hello!').text
    def self.chat(messages = nil, provider: nil, model: nil, **options)
      current_context.chat(messages, provider: provider, model: model, **options)
    end

    # Embeds text with a new client and returns an {Embedding}, in the
    # current context.
    #
    # @param input [String, Array<String>]
    # @param provider [Symbol, String, nil] defaults to the configured +default_provider+
    # @param model [String, nil] defaults to the provider section's
    #   +embedding_model+; one of them is required
    # @param dimensions [Integer, nil] see {Client#embedding}
    # @param options [Hash] client options (+api_key:+, +base_url:+,
    #   +egress_policy:+, ...)
    # @return [Embedding] one vector per input, in input order
    # @example
    #   Cosmos::Llm.embed(%w[cat dog], provider: :openai, model: 'text-embedding-3-small').vectors.size # => 2
    def self.embed(input, provider: nil, model: nil, dimensions: nil, **options)
      current_context.embed(input, provider: provider, model: model, dimensions: dimensions, **options)
    end

    # Lists available models for a provider.
    #
    # @param provider [Symbol, nil] defaults to the configured +default_provider+
    # @param options [Hash] Provider options (e.g., api_key)
    # @return [Array<String>] List of available model IDs
    # @example List OpenAI models
    #   models = Cosmos::Llm.models(:openai)
    #   puts models.inspect
    def self.models(provider = nil, **options)
      current_context.models(provider, **options)
    end
  end
end

require 'cosmos/llm/config_context'

require 'cosmos/llm/usage'
require 'cosmos/llm/embedding'
require 'cosmos/llm/extraction'
require 'cosmos/llm/model_registry'
require 'cosmos/llm/media'
require 'cosmos/llm/message'
require 'cosmos/llm/completion_request'
require 'cosmos/llm/protocol'
require 'cosmos/llm/provider'
require 'cosmos/llm/wire'
require 'cosmos/llm/providers'
require 'cosmos/llm/client'
require 'cosmos/llm/chat'
require 'cosmos/llm/response_helpers'
require 'cosmos/llm/provider_utilities'

# Load global convenience functions for easier access
# Users can skip this by requiring 'cosmos/llm/core' instead of 'cosmos/llm'
require 'cosmos/llm/convenience' unless ENV['DLLM_NO_CONVENIENCE']

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
