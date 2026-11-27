# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/anthropic_messages'

module Cosmos
  module Llm
    module Providers
      # Anthropic, over the Messages API ({Protocols::AnthropicMessages}).
      #
      # The key goes in +x-api-key+ (+anthropic+ configuration entry or
      # +ANTHROPIC_API_KEY+). The base URL is +base_url:+, then
      # +ANTHROPIC_BASE_URL+ (a proxy, regional gateway or test double), then
      # {BASE_URL}. Anthropic has no embeddings API.
      #
      # @example Basic completion
      #   provider = Cosmos::Llm::Providers::Anthropic.new(api_key: 'your-api-key')
      #   response = provider.completion(
      #     model: 'claude-sonnet-4-5',
      #     messages: [{ role: 'user', content: 'Hello, world!' }]
      #   )
      #   puts response.choices.first.to_s
      #
      # @example Completion with a system message, hoisted to +system+
      #   provider.completion(
      #     model: 'claude-sonnet-4-5',
      #     messages: [
      #       { role: 'system', content: 'You are a helpful assistant.' },
      #       { role: 'user', content: 'Hello!' }
      #     ]
      #   )
      #
      # @see https://docs.anthropic.com/claude/docs/messages-overview Anthropic Messages API Documentation
      class Anthropic < Cosmos::Llm::Provider
        BASE_URL = 'https://api.anthropic.com'
        API_VERSION = '2023-06-01'

        api_key_env 'ANTHROPIC_API_KEY'
        base_url_env 'ANTHROPIC_BASE_URL'
        protocol :anthropic_messages, Protocols::AnthropicMessages
        legacy_constants 'Anthropic'

        # @return [Array<String>] supported Claude model identifiers
        def self.models
          ['claude-3-5-sonnet-20240620', 'claude-3-opus-20240229', 'claude-3-haiku-20240307']
        end

        # @return [Array<String>] see {.models}
        def models
          self.class.models
        end

        # @raise [NotImplementedError] Anthropic does not provide embedding APIs
        def embedding(model:, input:, **options)
          raise NotImplementedError, 'Anthropic does not provide embedding APIs'
        end

        private

        def headers(_operation) = { 'x-api-key' => @api_key, 'anthropic-version' => API_VERSION }
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
