# frozen_string_literal: true

require 'json'
require 'cosmos/llm/errors'
require 'cosmos/llm/egress'
require 'cosmos/llm/transport'
require 'cosmos/llm/provider_settings'

module Cosmos
  module Llm
    # The data half of a {Configuration}: what a config file holds, and
    # what {Configuration#to_config} gives back. Mirrors the Rust +Config+
    # (+cosmos-llm/src/config.rs+): a default provider, an egress policy and
    # a section per provider, plus the Ruby client's transport, logging,
    # attachment and model-registry settings.
    #
    # Live objects (a logger, attachment converters, a {ModelRegistry}) are
    # not data and stay on the {Configuration}.
    #
    # The JSON shape, every key optional:
    #
    #   {
    #     "v": 1,
    #     "default_provider": "anthropic",
    #     "providers": { "anthropic": { "api_key": "sk-ant-...", "model": "claude-sonnet-4-6" } },
    #     "transport": { "timeout": 120, "max_retries": 2 },
    #     "egress_policy": { "mode": "allowlist", "base_urls": ["https://api.anthropic.com"] },
    #     "log_level": "info", "log_bodies": false, "redact_error_messages": true,
    #     "attachment_max_bytes": 20000000, "assume_model_exists": false,
    #     "models_file": "~/models.json"
    #   }
    #
    # An unknown key raises {ConfigurationError}, at the top level here and
    # inside a provider section when it is applied ({ProviderSettings}).
    # TrongoScript files will load into the same shape once it has a Ruby
    # binding; until then files are JSON or YAML.
    Config = Data.define(:default_provider, :providers, :transport, :egress_policy, :log_level, :log_bodies,
                         :redact_error_messages, :attachment_max_bytes, :assume_model_exists, :models_file) do
      def initialize(default_provider: nil, providers: {}, transport: nil, egress_policy: nil, log_level: nil, # rubocop:disable Metrics/ParameterLists
                     log_bodies: nil, redact_error_messages: nil, attachment_max_bytes: nil,
                     assume_model_exists: nil, models_file: nil)
        super(default_provider: default_provider&.to_s,
              providers: providers.to_h { |k, v| [k.to_s, v.to_h.transform_keys(&:to_s).freeze] }.freeze,
              transport: transport && Transport::Settings.coerce(transport),
              egress_policy: egress_policy && Egress::Policy.coerce(egress_policy),
              log_level: log_level&.to_sym, log_bodies: log_bodies, redact_error_messages: redact_error_messages,
              attachment_max_bytes: attachment_max_bytes, assume_model_exists: assume_model_exists,
              models_file: models_file)
      end

      # @param hash [Hash] the {#to_h} shape; string or symbol keys
      # @return [Config]
      # @raise [ConfigurationError] for an unknown key or a newer +v+
      def self.from_h(hash)
        hash = hash.to_h.transform_keys(&:to_s)
        version = hash.delete('v') || Config::VERSION
        raise ConfigurationError, "unsupported config version #{version}" if version.to_i > Config::VERSION

        unknown = hash.keys - members.map(&:to_s)
        unless unknown.empty?
          raise ConfigurationError,
                "unknown config key(s) #{unknown.join(', ')}; known: #{members.join(', ')}"
        end

        new(**hash.transform_keys(&:to_sym))
      rescue ArgumentError => e
        raise ConfigurationError, "invalid config: #{e.message}"
      end

      # Reads a config file: +.json+, or +.yml+ / +.yaml+.
      #
      # @param path [String]
      # @return [Config]
      # @raise [ConfigurationError] for another extension, a parse error or
      #   an unknown key
      def self.load(path)
        text = File.read(path)
        data = case File.extname(path).downcase
               when '.json' then JSON.parse(text)
               when '.yml', '.yaml' then load_yaml(text)
               else raise ConfigurationError, "#{path}: config files are .json, .yml or .yaml"
               end
        from_h(data || {})
      rescue JSON::ParserError => e
        raise ConfigurationError, "#{path}: #{e.message}"
      end

      # @api private
      def self.load_yaml(text)
        require 'yaml'
        YAML.safe_load(text, aliases: false)
      rescue Psych::SyntaxError => e
        raise ConfigurationError, e.message
      end

      # @return [Hash] JSON-ready; unset fields are left out
      def to_h
        out = { 'v' => Config::VERSION }
        members.each do |name|
          value = public_send(name)
          next if value.nil? || (name == :providers && value.empty?)

          out[name.to_s] = value.respond_to?(:to_h) && !value.is_a?(Hash) ? value.to_h : plain(value)
        end
        out
      end

      # @return [String]
      def to_json(*args) = to_h.to_json(*args)

      # @return [String] with provider secrets masked
      def inspect
        masked = providers.transform_values do |section|
          section.to_h { |k, v| [k, k == 'api_key' ? ProviderSettings.mask(v) : v] }
        end
        "#<data #{self.class.name} #{to_h.merge('providers' => masked).except('v').inspect}>"
      end
      alias_method :to_s, :inspect

      private

      def plain(value) = value.is_a?(Symbol) ? value.to_s : value
    end

    # The {Config} format version this reader writes and understands.
    Config::VERSION = 1
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
