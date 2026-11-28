# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/chat_completions'

module Cosmos
  module Llm
    module Providers
      # OpenAI, over chat completions.
      #
      # Chat, streaming, embeddings and the model list all go through
      # {Protocols::ChatCompletions}; this class adds the base URL, the key
      # (+openai+ configuration entry or +OPENAI_API_KEY+) and the optional
      # +OpenAI-Organization+ header.
      #
      # @example Basic completion
      #   provider = Cosmos::Llm::Providers::OpenAI.new(api_key: 'your-api-key')
      #   response = provider.completion(
      #     model: 'gpt-4o-mini',
      #     messages: [{ role: 'user', content: 'Hello, world!' }]
      #   )
      #   puts response.choices.first.to_s
      #
      # @example Streaming response
      #   provider.stream(model: 'gpt-4o', messages: messages) do |chunk|
      #     print chunk.to_s
      #   end
      #
      # @example Text embedding
      #   provider.embedding(model: 'text-embedding-3-small', input: 'Some text to embed').embedding
      #
      # @see https://platform.openai.com/docs/api-reference OpenAI API Documentation
      class OpenAI < Cosmos::Llm::Provider
        BASE_URL = 'https://api.openai.com/v1'

        api_key_env 'OPENAI_API_KEY'
        config_option :organization
        protocol :chat_completions, Protocols::ChatCompletions
        legacy_constants 'OpenAI'

        # @!attribute [rw] organization
        #   @return [String, nil] the OpenAI organization ID for enterprise accounts
        attr_accessor :organization

        # @param api_key [String, nil] defaults to the configured key or +OPENAI_API_KEY+
        # @param organization [String, nil] defaults to the configured
        #   +organization+, else +ENV['OPENAI_ORGANIZATION']+
        # @param base_url [String, nil] defaults to {BASE_URL}
        def initialize(api_key: nil, organization: nil, base_url: nil)
          super(api_key: api_key, base_url: base_url)
          @organization = organization || configured(:organization) || ENV.fetch('OPENAI_ORGANIZATION', nil)
        end

        private

        def headers(operation)
          out = super
          out['OpenAI-Organization'] = @organization if @organization
          out
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
