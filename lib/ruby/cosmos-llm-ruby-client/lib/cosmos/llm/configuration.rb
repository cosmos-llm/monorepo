# frozen_string_literal: true

# frozen_string_literal: true

require 'ostruct'
require 'cosmos/llm/transport'

module Cosmos
  module Llm
    # Configuration class for managing LLM provider settings and API keys.
    #
    # This class provides a centralized configuration management system for the Durable LLM gem.
    # It supports dynamic provider configuration through method_missing, automatic loading from
    # environment variables using the `CLLM__` prefix pattern, and optional integration with
    # Datasette LLM configuration files.
    #
    # ## Basic Usage
    #
    # ```ruby
    # config = Cosmos::Llm::Configuration.new
    #
    # # Configure providers dynamically
    # config.openai = { api_key: 'sk-...', model: 'gpt-4' }
    # config.anthropic.api_key = 'sk-ant-...'
    #
    # # Set default provider
    # config.default_provider = 'anthropic'
    # ```
    #
    # ## Environment Variable Configuration
    #
    # Configuration can be loaded from environment variables using the `CLLM__` prefix:
    #
    # ```bash
    # export CLLM__OPENAI__API_KEY=sk-your-key
    # export CLLM__ANTHROPIC__API_KEY=sk-ant-your-key
    # export CLLM__OPENAI__MODEL=gpt-4
    # ```
    #
    # ## Datasette LLM Integration
    #
    # The configuration automatically loads API keys from Datasette LLM's configuration file
    # at `~/.config/io.datasette.llm/keys.json` when `load_from_datasette` is called.
    #
    # @example Dynamic provider configuration
    #   config = Cosmos::Llm::Configuration.new
    #   config.openai.api_key = 'sk-...'
    #   config.anthropic = { api_key: 'sk-ant-...', model: 'claude-3' }
    #
    # @example Environment variable loading
    #   ENV['CLLM__OPENAI__API_KEY'] = 'sk-...'
    #   config = Cosmos::Llm::Configuration.new # Automatically loads from env
    #
    # @example Datasette integration
    #   config.load_from_datasette # Loads from ~/.config/io.datasette.llm/keys.json
    #
    # @see Cosmos::Llm::Client
    # @see Cosmos::Llm::Providers
    class Configuration
      # Prefix for environment variables read by {#load_from_env}.
      ENV_PREFIX = 'CLLM__'

      # Former prefix, still accepted with a deprecation warning.
      LEGACY_ENV_PREFIX = 'DLLM__'

      ENV_PREFIXES = [ENV_PREFIX, LEGACY_ENV_PREFIX].freeze
      private_constant :ENV_PREFIXES

      # @return [String] The default provider name to use when none is specified
      attr_accessor :default_provider

      # Timeouts and retries for every provider, unless a client overrides
      # them (see {Transport::Settings#merge} for the options).
      #
      # @example
      #   Cosmos::Llm.configure do |config|
      #     config.transport = { timeout: 120, max_retries: 5 }
      #   end
      #
      # @return [Transport::Settings]
      def transport = @transport ||= Transport::Settings.new

      # @param value [Transport::Settings, Hash, nil] +nil+ restores the defaults
      def transport=(value)
        @transport = value.nil? ? nil : Transport::Settings.coerce(value)
      end

      # @return [Logger, nil] where {Instrumentation} writes one line per
      #   event (and bodies, with {#log_bodies}); nil logs nothing
      attr_accessor :logger

      # @return [Symbol, nil] the lowest level written to {#logger}
      #   (+:debug+, +:info+, +:warn+, +:error+); nil means +:info+
      attr_accessor :log_level

      # @return [Boolean] log request and response bodies at +:debug+,
      #   credentials scrubbed ({Instrumentation::BodyFilter}). Off by
      #   default: bodies hold the conversation.
      attr_accessor :log_bodies

      # @return [Boolean] keep only the status, provider and error code in
      #   the messages of provider errors, and leave +provider_message+
      #   nil. Off by default. Providers sometimes echo the prompt back in
      #   error text, so turn it on where error messages reach logs or
      #   users that must not see conversations.
      attr_accessor :redact_error_messages

      # Converters that turn an attachment a provider or model cannot take
      # into text, keyed by MIME type (+"text/csv"+, +"image/*"+, +"*"+);
      # see {Attachment::Converters}. Starts with the shipped text
      # converter under +"*"+.
      #
      # @example
      #   config.attachment_converters['application/vnd.openxmlformats-officedocument.wordprocessingml.document'] =
      #     [->(att) { Docx.to_text(att.data) }]
      #
      # @return [Hash{String => Array<#call>}]
      def attachment_converters
        @attachment_converters ||= Attachment::Converters.defaults
      end

      # @param table [Hash{String => Array<#call>}, nil] nil restores the defaults
      attr_writer :attachment_converters

      # @return [Integer] the largest attachment the client fetches itself
      #   (bytes); defaults to {Attachment::Fetcher::MAX_BYTES}
      def attachment_max_bytes = @attachment_max_bytes || Attachment::Fetcher::MAX_BYTES

      # @param bytes [Integer, nil]
      attr_writer :attachment_max_bytes

      # @return [Hash<Symbol, OpenStruct>] Hash of provider configurations keyed by provider name
      attr_reader :providers

      # Initializes a new Configuration instance.
      #
      # Creates an empty providers hash, sets the default provider to 'openai',
      # and automatically loads configuration from environment variables.
      #
      # @return [Configuration] A new configuration instance
      def initialize
        @providers = {}
        @default_provider = 'openai'
        load_from_env
      end

      # Clears all provider configurations and resets to defaults.
      #
      # This method removes all configured providers, resets the default provider
      # to 'openai', and reloads configuration from environment variables.
      #
      # @return [void]
      def clear
        @providers.clear
        @transport = nil
        @logger = nil
        @log_level = nil
        @log_bodies = nil
        @redact_error_messages = nil
        @attachment_converters = nil
        @attachment_max_bytes = nil
        @default_provider = 'openai'
        load_from_env
      end

      # Loads API keys from Datasette LLM configuration file.
      #
      # This method attempts to load API keys from the Datasette LLM configuration
      # file located at `~/.config/io.datasette.llm/keys.json`. If the file exists
      # and contains valid JSON, it will populate the API keys for any configured
      # providers that have matching entries in the file.
      #
      # The method gracefully handles missing files, invalid JSON, and other
      # file system errors by issuing warnings and continuing execution.
      #
      # @return [void]
      # @example Load Datasette configuration
      #   config = Cosmos::Llm::Configuration.new
      #   config.load_from_datasette # Loads keys from ~/.config/io.datasette.llm/keys.json
      def load_from_datasette
        config_file = File.expand_path('~/.config/io.datasette.llm/keys.json')

        return unless File.exist?(config_file)

        begin
          config_data = JSON.parse(File.read(config_file))

          Cosmos::Llm::Providers.providers.each do |provider|
            next unless config_data[provider.to_s]

            @providers[provider.to_sym] ||= OpenStruct.new
            @providers[provider.to_sym].api_key = config_data[provider.to_s]
          end
        rescue JSON::ParserError => e
          warn "Error parsing Datasette LLM configuration file at #{config_file}"
          warn "The file may be corrupted. Please check the JSON format."
        rescue StandardError => e
          warn "Error loading Datasette LLM configuration: #{e.message}"
          warn "Continuing with environment variable and programmatic configuration."
        end
      end

      # Loads configuration from environment variables.
      #
      # This method scans all environment variables for those starting with the
      # `CLLM__` prefix and automatically configures provider settings based on
      # the variable names. The format is `CLLM__PROVIDER__SETTING=value`.
      #
      # For example:
      # - `CLLM__OPENAI__API_KEY=sk-...` sets the API key for OpenAI
      # - `CLLM__ANTHROPIC__MODEL=claude-3` sets the default model for Anthropic
      #
      # Provider and setting names are converted to lowercase symbols for consistency.
      #
      # @return [void]
      # @example Environment variable configuration
      #   ENV['CLLM__OPENAI__API_KEY'] = 'sk-...'
      #   ENV['CLLM__ANTHROPIC__MODEL'] = 'claude-3'
      #   config = Cosmos::Llm::Configuration.new # Automatically loads these values
      def load_from_env
        legacy = []
        ENV.each do |key, value|
          provider, setting = parse_env_key(key, value)
          next unless provider

          if key.start_with?(LEGACY_ENV_PREFIX)
            legacy << key
            # The current prefix wins when both are set.
            next if ENV.key?(ENV_PREFIX + key.delete_prefix(LEGACY_ENV_PREFIX))
          end

          (@providers[provider] ||= OpenStruct.new)[setting] = value
        end
        warn_legacy_env(legacy) unless legacy.empty?
      end

      # Provides dynamic access to provider configurations.
      #
      # This method implements dynamic method dispatch for provider configuration.
      # It allows accessing and setting provider configurations using method calls
      # like `config.openai` or `config.openai = { api_key: '...' }`.
      #
      # ## Getter Methods
      #
      # When called without an assignment (e.g., `config.openai`), it returns
      # an OpenStruct for the specified provider, creating one if it doesn't exist.
      #
      # ## Setter Methods
      #
      # When called with an assignment (e.g., `config.openai = ...`), it sets
      # the configuration for the provider:
      #
      # - If passed a Hash, merges the hash values into the provider's OpenStruct
      # - If passed any other object, replaces the provider's configuration entirely
      #
      # @param method_name [Symbol] The method name being called
      # @param args [Array] Arguments passed to the method
      # @return [OpenStruct] For getter calls, returns the provider configuration
      # @return [Object] For setter calls, returns the assigned value
      # @example Dynamic getter
      #   config.openai # => #<OpenStruct>
      # @example Hash setter (merges values)
      #   config.openai = { api_key: 'sk-...', model: 'gpt-4' }
      # @example Object setter (replaces configuration)
      #   config.openai = OpenStruct.new(api_key: 'sk-...')
      def method_missing(method_name, *args)
        provider_name = method_name.to_s.chomp('=').to_sym

        if method_name.to_s.end_with?('=')
          @providers[provider_name] ||= OpenStruct.new
          if args.first.is_a?(Hash)
            args.first.each { |k, v| @providers[provider_name][k] = v }
          else
            @providers[provider_name] = args.first
          end
        else
          @providers[provider_name] ||= OpenStruct.new
        end
      end

      # Indicates whether the configuration responds to the given method.
      #
      # This method always returns true to support dynamic provider configuration
      # methods. Any method call on the configuration object is considered valid
      # since providers are created dynamically as needed.
      #
      # @param method_name [Symbol] The method name to check
      # @param include_private [Boolean] Whether to include private methods
      # @return [Boolean] Always returns true
      def respond_to_missing?(_method_name, _include_private = false)
        true
      end

      private

      # Returns +[provider, setting]+ for a +CLLM__PROVIDER__SETTING+ variable,
      # or nil when the key is not ours, is malformed, or the value is blank.
      def parse_env_key(key, value)
        return unless key.start_with?(*ENV_PREFIXES)
        return if value.nil? || value.strip.empty?

        parts = key.split('__')
        return if parts.length < 3

        [parts[1].downcase.to_sym, parts[2].downcase.to_sym]
      end

      def warn_legacy_env(keys)
        return if self.class.legacy_env_warned

        self.class.legacy_env_warned = true
        warn "Cosmos::Llm: the #{LEGACY_ENV_PREFIX} environment prefix is deprecated; " \
             "rename #{keys.sort.join(', ')} to use #{ENV_PREFIX}."
      end

      class << self
        attr_accessor :legacy_env_warned
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
