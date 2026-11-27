# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/huggingface_inference'

module Cosmos
  module Llm
    module Providers
      # Hugging Face, over the Inference API
      # ({Protocols::HuggingfaceInference}).
      #
      # The key is read from the +huggingface+ configuration entry or
      # +HUGGINGFACE_API_KEY+. The model list is a fixed one.
      #
      # @example
      #   provider = Cosmos::Llm::Providers::Huggingface.new(api_key: 'your-api-key')
      #   provider.completion(model: 'gpt2', inputs: 'Once upon a time').choices.first.to_s
      class Huggingface < Cosmos::Llm::Provider
        BASE_URL = 'https://api-inference.huggingface.co'

        api_key_env 'HUGGINGFACE_API_KEY'
        protocol :huggingface_inference, Protocols::HuggingfaceInference
        legacy_constants 'Huggingface'

        # @return [Array<String>] a few models the Inference API serves
        def self.models
          %w[gpt2 bert-base-uncased distilbert-base-uncased]
        end

        # @return [Array<String>] see {.models}
        def models
          self.class.models
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
