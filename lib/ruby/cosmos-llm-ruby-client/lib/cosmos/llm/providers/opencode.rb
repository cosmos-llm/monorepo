# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/chat_completions'

module Cosmos
  module Llm
    module Providers
      # OpenCode Zen, which speaks OpenAI chat completions.
      #
      # Chat, streaming, embeddings and the model list all go through
      # {Protocols::ChatCompletions}. The key is read from the +opencode+
      # configuration entry or +OPENCODE_API_KEY+.
      #
      # @example
      #   provider = Cosmos::Llm::Providers::Opencode.new(api_key: 'your-api-key')
      #   provider.completion(model: 'some-model', messages: [{ role: 'user', content: 'Hello' }]).text
      class Opencode < Cosmos::Llm::Provider
        BASE_URL = 'https://opencode.ai/zen/v1'

        api_key_env 'OPENCODE_API_KEY'
        protocol :chat_completions, Protocols::ChatCompletions
        legacy_constants 'Opencode'
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
