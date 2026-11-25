# frozen_string_literal: true

# This file implements the Isoquant provider. Isoquant serves open-weight models (GLM, DeepSeek)
# behind an OpenAI-compatible chat completions API, so the response wrappers reuse the OpenAI
# provider's classes, which already handle tool calls and streaming deltas.

require 'cosmos/llm/http_client'
require 'json'
require 'cosmos/llm/errors'
require 'cosmos/llm/providers/base'
require 'cosmos/llm/providers/openai'

module Cosmos
  module Llm
    module Providers
      # Isoquant provider for OpenAI-compatible chat completions.
      #
      # Which request fields a model accepts depends on the model; call {#models}
      # for the ids available to the account. +reasoning_effort+ is passed through
      # as given, and the accepted levels depend on the model: GLM models take
      # +low+, +high+ or +max+ (default +max+); DeepSeek models take +none+, +low+
      # or +high+ (default +high+).
      #
      # @example Basic completion
      #   provider = Cosmos::Llm::Providers::Isoquant.new(api_key: 'your-api-key')
      #   response = provider.completion(
      #     model: 'deepseek-v4.1-flash-1017-fast',
      #     messages: [{ role: 'user', content: 'Hello!' }],
      #     reasoning_effort: 'low'
      #   )
      #   puts response.choices.first.to_s
      #
      # @example Require zero data retention
      #   provider = Cosmos::Llm::Providers::Isoquant.new(zero_data_retention: true)
      #
      # @see https://isoquant.ai/docs Isoquant API reference
      class Isoquant < Cosmos::Llm::Providers::Base
        BASE_URL = 'https://api.isoquant.ai/v1'

        # Returns the default API key, checking configuration and then +ISOQUANT_API_KEY+.
        #
        # @return [String, nil] The API key or nil if not found
        def default_api_key
          begin
            Cosmos::Llm.configuration.isoquant&.api_key
          rescue NoMethodError
            nil
          end || ENV['ISOQUANT_API_KEY']
        end

        # @!attribute [rw] api_key
        #   @return [String, nil] The API key used for authentication
        # @!attribute [rw] zero_data_retention
        #   @return [Boolean] Whether requests send +Isoquant-ZDR: required+
        attr_accessor :api_key, :zero_data_retention

        # @param api_key [String, nil] The API key. If nil, uses {#default_api_key}
        # @param base_url [String, nil] API root. If nil, uses +ISOQUANT_BASE_URL+ or {BASE_URL}
        # @param zero_data_retention [Boolean] Send +Isoquant-ZDR: required+ on every request
        def initialize(api_key: nil, base_url: nil, zero_data_retention: false)
          super(api_key: api_key)
          @zero_data_retention = zero_data_retention
          @conn = Cosmos::Llm::HttpClient.new(url: base_url || ENV['ISOQUANT_BASE_URL'] || BASE_URL)
        end

        # Performs a chat completion request.
        #
        # @param options [Hash] The completion options including model, messages, etc.
        # @return [IsoquantResponse] The parsed response
        def completion(options)
          response = @conn.post('chat/completions') do |req|
            apply_headers(req.headers)
            req.body = options
          end

          handle_response(response)
        end

        # Isoquant does not document an embeddings endpoint.
        #
        # @raise [NotImplementedError] Always
        def embedding(model:, input:, **options)
          raise NotImplementedError, 'Isoquant does not provide an embeddings endpoint'
        end

        # Retrieves the model ids available to the account.
        #
        # @return [Array<String>] Array of model IDs
        def models
          response = @conn.get('models') do |req|
            apply_headers(req.headers)
          end

          handle_response(response).data.map { |model| model['id'] }
        end

        # @return [Boolean] True, indicating this provider supports streaming
        def self.stream?
          true
        end

        # Performs a streaming chat completion request.
        #
        # @param options [Hash] The completion options including model, messages, etc.
        # @yield [IsoquantStreamResponse] Each chunk of the streaming response
        def stream(options, &block)
          response = @conn.post_stream('chat/completions') do |stream|
            stream.on_chunk { |chunk| block.call(IsoquantStreamResponse.new(chunk)) }
            apply_headers(stream.headers)
            stream.headers['Accept'] = 'text/event-stream'
            stream.body = streaming_body(options)
          end

          handle_response(response)
        end

        private

        def streaming_body(options)
          opts = options.merge(stream: true)
          opts['temperature'] = opts['temperature'].to_f if opts['temperature']
          opts
        end

        def apply_headers(headers)
          headers['Authorization'] = "Bearer #{@api_key}" if @api_key
          headers['Isoquant-ZDR'] = 'required' if @zero_data_retention
        end

        def handle_response(response, response_class = IsoquantResponse)
          case response.status
          when 200..299 then response_class.new(response.body)
          when 401, 403 then raise Cosmos::Llm::AuthenticationError, parse_error_message(response)
          when 429 then raise Cosmos::Llm::RateLimitError, parse_error_message(response)
          when 400..499 then raise Cosmos::Llm::InvalidRequestError, parse_error_message(response)
          when 500..599 then raise Cosmos::Llm::ServerError, parse_error_message(response)
          else raise Cosmos::Llm::APIError, "Unexpected response code: #{response.status}"
          end
        end

        def parse_error_message(response)
          body = response.body
          if body.is_a?(String)
            body = begin
              JSON.parse(body)
            rescue StandardError
              nil
            end
          end
          message = (body.is_a?(Hash) && body.dig('error', 'message')) || response.body
          "#{response.status} Error: #{message}"
        end

        # Response wrapper for Isoquant chat completions.
        class IsoquantResponse < Cosmos::Llm::Providers::OpenAI::OpenAIResponse; end

        # Stream chunk wrapper for Isoquant streaming.
        #
        # With +stream_options: { include_usage: true }+ the last chunk carries
        # +usage+ and an empty +choices+ array; that chunk has nil +choices+ and
        # renders as an empty string.
        class IsoquantStreamResponse
          attr_reader :choices, :usage

          def initialize(parsed)
            first = Array(parsed['choices']).first
            @choices = first && Cosmos::Llm::Providers::OpenAI::OpenAIStreamChoice.new(first)
            @usage = parsed['usage']
          end

          def to_s
            @choices.to_s
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
