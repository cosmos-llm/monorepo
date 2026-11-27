# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/chat_completions'

module Cosmos
  module Llm
    module Providers
      # DeepSeek, which speaks OpenAI chat completions.
      #
      # Chat, streaming, embeddings and the model list all go through
      # {Protocols::ChatCompletions}. The key is read from the +deepseek+
      # configuration entry or +DEEPSEEK_API_KEY+.
      #
      # @example
      #   provider = Cosmos::Llm::Providers::DeepSeek.new(api_key: 'your-api-key')
      #   provider.completion(model: 'some-model', messages: [{ role: 'user', content: 'Hello' }]).text
      class DeepSeek < Cosmos::Llm::Provider
        BASE_URL = 'https://api.deepseek.com'

        api_key_env 'DEEPSEEK_API_KEY'
        protocol :chat_completions, Protocols::ChatCompletions
        legacy_constants 'DeepSeek'
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
