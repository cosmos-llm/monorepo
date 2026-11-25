# frozen_string_literal: true

# This file implements the Hugging Face provider for accessing Hugging Face's inference API models.

require 'cosmos/llm/http_client'
require 'json'
require 'cosmos/llm/errors'
require 'cosmos/llm/providers/base'

module Cosmos
  module Llm
    module Providers
      # Hugging Face provider for accessing Hugging Face's inference API models.
      #
      # Provides completion, embedding, and streaming capabilities with authentication
      # handling, error management, and response normalization.
      class Huggingface < Cosmos::Llm::Providers::Base
        BASE_URL = 'https://api-inference.huggingface.co'

        def default_api_key
          Cosmos::Llm.configuration.huggingface&.api_key || ENV['HUGGINGFACE_API_KEY']
        end

        attr_accessor :api_key

        def initialize(api_key: nil)
          @api_key = api_key || default_api_key
          @conn = Cosmos::Llm::HttpClient.new(url: BASE_URL)
          super()
        end

        def completion(options)
          model = options.delete(:model) || 'gpt2'
          response = @conn.post("models/#{model}") do |req|
            req.headers['Authorization'] = "Bearer #{@api_key}"
            req.body = options
          end

          handle_response(response)
        end

        def embedding(model:, input:, **options)
          response = @conn.post("models/#{model}") do |req|
            req.headers['Authorization'] = "Bearer #{@api_key}"
            req.body = { inputs: input, **options }
          end

          handle_response(response, HuggingfaceEmbeddingResponse)
        end

        def models
          self.class.models
        end

        def self.stream?
          true
        end
        def stream(options, &block)
          model = options.delete(:model) || 'gpt2'
          options[:stream] = true

          response = @conn.post_stream("models/#{model}") do |stream|
            stream.on_chunk { |chunk| block.call(HuggingfaceStreamResponse.new(chunk)) }
            stream.headers['Authorization'] = "Bearer #{@api_key}"
            stream.headers['Accept'] = 'text/event-stream'
            stream.body = options
          end

          handle_response(response)
        end

        def self.models
          %w[gpt2 bert-base-uncased distilbert-base-uncased] # could use expansion
        end

        private

        def handle_response(response, response_class = HuggingfaceResponse)
          return response_class.new(response.body) if (200..299).cover?(response.status)

          error_class = error_class_for_status(response.status)
          raise error_class, response.body['error'] || "HTTP #{response.status}"
        end

        def error_class_for_status(status)
          case status
          when 401 then Cosmos::Llm::AuthenticationError
          when 429 then Cosmos::Llm::RateLimitError
          when 400..499 then Cosmos::Llm::InvalidRequestError
          when 500..599 then Cosmos::Llm::ServerError
          else Cosmos::Llm::APIError
          end
        end

        # Response wrapper for Hugging Face completion API responses.
        class HuggingfaceResponse
          attr_reader :raw_response

          def initialize(response)
            @raw_response = response
          end

          def choices
            [HuggingfaceChoice.new(@raw_response)]
          end

          def to_s
            choices.map(&:to_s).join(' ')
          end
        end

        # Individual choice from Hugging Face completion response.
        class HuggingfaceChoice
          attr_reader :text

          def initialize(choice)
            @text = choice['generated_text']
          end

          def to_s
            @text
          end
        end

        # Response wrapper for Hugging Face embedding API responses.
        class HuggingfaceEmbeddingResponse
          attr_reader :embedding, :embeddings

          def initialize(data)
            @embedding = data
            @embeddings = data.is_a?(Array) && data.first.is_a?(Array) ? data : [data]
          end

          def to_a
            @embedding
          end
        end

        # Response wrapper for Hugging Face streaming API responses.
        class HuggingfaceStreamResponse
          attr_reader :token

          def initialize(parsed)
            @token = HuggingfaceStreamToken.new(parsed)
          end

          def to_s
            @token.to_s
          end
        end

        # Individual token from Hugging Face streaming response.
        class HuggingfaceStreamToken
          attr_reader :text

          def initialize(token)
            @text = token['token']['text']
          end

          def to_s
            @text || ''
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
