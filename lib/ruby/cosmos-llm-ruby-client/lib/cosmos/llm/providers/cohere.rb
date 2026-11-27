# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/cohere_chat'

module Cosmos
  module Llm
    module Providers
      # Cohere, over the v2 chat and embed API ({Protocols::CohereChat}).
      #
      # The key is read from the +cohere+ configuration entry or
      # +COHERE_API_KEY+.
      #
      # @example
      #   provider = Cosmos::Llm::Providers::Cohere.new(api_key: 'your-api-key')
      #   provider.embedding(model: 'embed-english-v3.0', input: %w[a b]).embeddings
      class Cohere < Cosmos::Llm::Provider
        BASE_URL = 'https://api.cohere.ai/v2'

        api_key_env 'COHERE_API_KEY'
        protocol :cohere_chat, Protocols::CohereChat
        legacy_constants 'Cohere'

        private

        def headers(operation)
          out = super
          out['Content-Type'] = 'application/json' if %i[chat embed].include?(operation)
          out
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
