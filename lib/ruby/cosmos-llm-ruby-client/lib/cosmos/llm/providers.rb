# frozen_string_literal: true

# This file serves as the main registry and loader for LLM providers in the Durable gem,
# providing a centralized interface to manage and discover available provider classes. It handles
# automatic loading of provider modules, maintains a dynamic list of registered providers, offers
# utility methods for model discovery and provider resolution based on model IDs, and includes
# provider aliases for backwards compatibility and convenience access.

require 'cosmos/llm/providers/openai'
require 'cosmos/llm/providers/anthropic'
require 'cosmos/llm/providers/cloudflare'
require 'cosmos/llm/providers/cohere'
require 'cosmos/llm/providers/groq'
require 'cosmos/llm/providers/huggingface'
require 'cosmos/llm/providers/azure_openai'
require 'cosmos/llm/providers/deepseek'
require 'cosmos/llm/providers/fireworks'
require 'cosmos/llm/providers/google'
require 'cosmos/llm/providers/isoquant'
require 'cosmos/llm/providers/mistral'
require 'cosmos/llm/providers/opencode'
require 'cosmos/llm/providers/openai_compatible'
require 'cosmos/llm/providers/openrouter'
require 'cosmos/llm/providers/perplexity'
require 'cosmos/llm/providers/scripted'
require 'cosmos/llm/providers/together'
require 'cosmos/llm/providers/xai'

module Cosmos
  module Llm
    # Main module for LLM providers, providing registry and utility methods
    module Providers
      # Loads all provider files in the providers directory.
      #
      # This method dynamically requires all Ruby files in the providers subdirectory,
      # ensuring that all provider classes are loaded and available for use.
      #
      # @return [void]
      def self.load_all
        Dir[File.join(__dir__, 'providers', '*.rb')].sort.each { |file| require file }
      end

      # Registers a provider class under a slug, so +Cosmos::Llm.new(slug)+
      # and {.provider_class_for} find it. Registering a slug again replaces
      # the class.
      #
      # @param slug [Symbol, String]
      # @param klass [Class] a {Cosmos::Llm::Provider} (or {Base}) subclass
      # @param aliases [Array<Symbol>] other slugs that resolve to +klass+ but
      #   are not listed by {.providers}
      # @return [Class] +klass+
      # @example
      #   Cosmos::Llm::Providers.register(:acme, Acme)
      #   Cosmos::Llm.new(:acme, api_key: '...')
      def self.register(slug, klass, aliases: [])
        registry[slug.to_sym] = klass
        aliases.each { |name| registry_aliases[name.to_sym] = klass }
        @providers = nil
        klass
      end

      # @return [Hash{Symbol => Class}] registered providers by slug
      def self.registry
        @registry ||= {}
      end

      # @api private
      def self.registry_aliases
        @registry_aliases ||= {}
      end

      # Returns the provider class for a given provider symbol.
      #
      # Registered slugs and aliases are looked up first; otherwise the
      # symbol is capitalized into a constant name under this module.
      #
      # @param provider_sym [Symbol, String] The provider symbol (e.g., :openai, :anthropic)
      # @return [Class] The provider class
      # @raise [NameError] If the provider class cannot be found
      def self.provider_class_for(provider_sym)
        sym = provider_sym.to_sym
        registry[sym] || registry_aliases[sym] || const_get(sym.to_s.capitalize)
      end

      # Returns a list of all available provider symbols.
      #
      # This method dynamically discovers all provider classes by inspecting the
      # module's constants and filtering for classes that inherit from Base,
      # excluding the Base class itself.
      #
      # @return [Array<Symbol>] Array of provider symbols
      def self.providers
        @providers ||= begin
          provider_classes = constants.select do |const_name|
            const = const_get(const_name)
            next if const.name.split('::').last == 'Base'

            const.is_a?(Class) && const < Cosmos::Llm::Providers::Base
          end

          provider_classes.map do |const_name|
            const_get(const_name).slug.to_sym
          end.concat(registry.keys).uniq
        end
      end

      # Returns a list of all available provider names as strings.
      #
      # Alias for providers that returns strings instead of symbols, useful for
      # display purposes in error messages and documentation.
      #
      # @return [Array<String>] Array of provider names
      def self.available_providers
        providers.map(&:to_s).sort
      end

      # Returns a flat list of all model IDs across all providers.
      #
      # This method aggregates model IDs from all available providers by calling
      # their models method. If a provider fails to return models (e.g., due to
      # missing API keys), it gracefully handles the error and continues.
      #
      # @return [Array<String>] Array of model IDs
      def self.model_ids
        providers.flat_map do |provider_sym|
          provider_class = provider_class_for(provider_sym)
          begin
            provider_class.models
          rescue StandardError
            []
          end
        end
      end

      # Finds the provider class that supports a given model ID.
      #
      # This method searches through all providers to find which one supports
      # the specified model ID. Returns nil if no provider supports the model.
      #
      # @param model_id [String] The model ID to search for
      # @return [Class, nil] The provider class that supports the model, or nil
      def self.model_id_to_provider(model_id)
        providers.each do |provider_sym|
          provider_class = provider_class_for(provider_sym)
          begin
            return provider_class if provider_class.models.include?(model_id)
          rescue StandardError
            next
          end
        end
        nil
      end

      Openai = OpenAI
      Claude = Anthropic
      Claude3 = Anthropic
      AzureOpenAI = AzureOpenai

      {
        openai: OpenAI, anthropic: Anthropic, cohere: Cohere, groq: Groq, huggingface: Huggingface,
        azureopenai: AzureOpenai, deepseek: DeepSeek, fireworks: Fireworks, google: Google, isoquant: Isoquant,
        mistral: Mistral, opencode: Opencode, openrouter: OpenRouter, perplexity: Perplexity, together: Together,
        xai: Xai
      }.each { |slug, klass| register(slug, klass) }
      registry_aliases[:azure_openai] = AzureOpenai
      register(:openai_compatible, OpenAICompatible, aliases: %i[openaicompatible])
      register(:ollama, Ollama)
      register(:scripted, Scripted)
      register(:cloudflare, Cloudflare, aliases: %i[workers_ai workersai])
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
