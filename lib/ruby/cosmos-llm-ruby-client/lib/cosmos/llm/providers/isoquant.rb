# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/chat_completions'

module Cosmos
  module Llm
    module Providers
      # Isoquant, an OpenAI-compatible gateway.
      #
      # Speaks {Protocols::ChatCompletions} for chat, streaming and the model
      # list; it has no embeddings endpoint. With +zero_data_retention: true+
      # every request carries +Isoquant-ZDR: required+, so the gateway routes
      # only to upstreams that keep no data. A 403 raises
      # {Cosmos::Llm::AuthenticationError}, as a 401 does.
      #
      # The base URL is +base_url:+, then +ISOQUANT_BASE_URL+, then {BASE_URL}.
      #
      # @example
      #   provider = Cosmos::Llm::Providers::Isoquant.new(zero_data_retention: true)
      #   provider.completion(model: 'glm-5.3', messages: [{ role: 'user', content: 'Hi' }]).text
      class Isoquant < Cosmos::Llm::Provider
        BASE_URL = 'https://api.isoquant.ai/v1'

        api_key_env 'ISOQUANT_API_KEY'
        base_url_env 'ISOQUANT_BASE_URL'
        protocol :chat_completions, Protocols::ChatCompletions
        omit_operations :embed
        legacy_constants 'Isoquant'

        # @return [Boolean] whether requests demand zero data retention
        attr_accessor :zero_data_retention

        # @param api_key [String, nil]
        # @param base_url [String, nil]
        # @param zero_data_retention [Boolean]
        def initialize(api_key: nil, base_url: nil, zero_data_retention: false)
          super(api_key: api_key, base_url: base_url)
          @zero_data_retention = zero_data_retention
        end

        private

        def headers(_operation)
          out = {}
          out['Authorization'] = "Bearer #{@api_key}" if @api_key
          out['Isoquant-ZDR'] = 'required' if @zero_data_retention
          out
        end

        def error_class_for(status)
          status == 403 ? AuthenticationError : super
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
