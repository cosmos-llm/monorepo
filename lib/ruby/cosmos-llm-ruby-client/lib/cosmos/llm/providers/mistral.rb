# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/chat_completions'

module Cosmos
  module Llm
    module Providers
      # Mistral AI, which speaks OpenAI chat completions.
      #
      # Chat, streaming, embeddings and the model list all go through
      # {Protocols::ChatCompletions}. The key is read from the +mistral+
      # configuration entry or +MISTRAL_API_KEY+.
      #
      # @example
      #   provider = Cosmos::Llm::Providers::Mistral.new(api_key: 'your-api-key')
      #   provider.completion(model: 'some-model', messages: [{ role: 'user', content: 'Hello' }]).text
      class Mistral < Cosmos::Llm::Provider
        BASE_URL = 'https://api.mistral.ai/v1'

        api_key_env 'MISTRAL_API_KEY'
        # Mistral rejects +stream_options+, and sends usage on the last
        # chunk anyway.
        protocol :chat_completions, Protocols::ChatCompletions, stream_usage: false
        legacy_constants 'Mistral'
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
