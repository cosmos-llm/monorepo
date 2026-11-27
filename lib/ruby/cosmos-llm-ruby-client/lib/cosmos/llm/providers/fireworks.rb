# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/chat_completions'

module Cosmos
  module Llm
    module Providers
      # Fireworks AI, which speaks OpenAI chat completions.
      #
      # Chat, streaming, embeddings and the model list all go through
      # {Protocols::ChatCompletions}. The key is read from the +fireworks+
      # configuration entry or +FIREWORKS_API_KEY+.
      #
      # @example
      #   provider = Cosmos::Llm::Providers::Fireworks.new(api_key: 'your-api-key')
      #   provider.completion(model: 'some-model', messages: [{ role: 'user', content: 'Hello' }]).text
      class Fireworks < Cosmos::Llm::Provider
        BASE_URL = 'https://api.fireworks.ai/inference/v1'

        api_key_env 'FIREWORKS_API_KEY'
        protocol :chat_completions, Protocols::ChatCompletions
        legacy_constants 'Fireworks'
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
