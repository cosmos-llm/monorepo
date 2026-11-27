# frozen_string_literal: true

# Anthropic provider for Claude models with completion and streaming support.

require 'cosmos/llm/http_client'
require 'json'
require 'cosmos/llm/errors'
require 'cosmos/llm/providers/base'
require 'cosmos/llm/wire'

module Cosmos
  module Llm
    module Providers
      # Anthropic provider for accessing Claude language models through their API.
      #
      # This provider implements the Cosmos::Llm::Providers::Base interface to provide
      # completion and streaming capabilities for Anthropic's Claude models including
      # Claude 3.5 Sonnet, Claude 3 Opus, and Claude 3 Haiku. It handles authentication
      # via API keys, supports system messages, and provides comprehensive error handling
      # for various Anthropic API error conditions.
      #
      # Key features:
      # - Message-based chat completions with multi-turn conversations
      # - Real-time streaming responses for interactive applications
      # - System message support for setting context
      # - Automatic model listing from predefined supported models
      # - Comprehensive error handling with specific exception types
      #
      # @example Basic completion
      #   provider = Cosmos::Llm::Providers::Anthropic.new(api_key: 'your-api-key')
      #   response = provider.completion(
      #     model: 'claude-3-5-sonnet-20240620',
      #     messages: [{ role: 'user', content: 'Hello, world!' }]
      #   )
      #   puts response.choices.first.to_s
      #
      # @example Completion with system message
      #   response = provider.completion(
      #     model: 'claude-3-5-sonnet-20240620',
      #     messages: [
      #       { role: 'system', content: 'You are a helpful assistant.' },
      #       { role: 'user', content: 'Hello!' }
      #     ]
      #   )
      #
      # @example Streaming response
      #   provider.stream(model: 'claude-3-5-sonnet-20240620', messages: messages) do |chunk|
      #     print chunk.to_s
      #   end
      #
      # @see https://docs.anthropic.com/claude/docs/messages-overview Anthropic Messages API Documentation
      class Anthropic < Cosmos::Llm::Providers::Base
        BASE_URL = 'https://api.anthropic.com'

        # @return [String, nil] The default API key for Anthropic, or nil if not configured
        def default_api_key
          Cosmos::Llm.configuration.anthropic&.api_key || ENV['ANTHROPIC_API_KEY']
        end

        # @return [String] The default base URL for Anthropic's API, or the
        #   value of ENV['ANTHROPIC_BASE_URL'] if set. Lets consumers point
        #   the provider at a proxy, regional gateway, or test double without
        #   touching the BASE_URL constant.
        def default_base_url
          ENV['ANTHROPIC_BASE_URL'] || BASE_URL
        end

        # @!attribute [rw] api_key
        #   @return [String, nil] The API key used for authentication with Anthropic
        attr_accessor :api_key

        # @!attribute [r] base_url
        #   @return [String] The base URL requests are sent to
        attr_reader :base_url

        # Initializes a new Anthropic provider instance.
        #
        # @param api_key [String, nil] The Anthropic API key. If nil, uses default_api_key
        # @param base_url [String, nil] The API base URL. If nil, uses default_base_url
        #   (ENV['ANTHROPIC_BASE_URL'] or BASE_URL)
        # @return [Anthropic] A new Anthropic provider instance
        def initialize(api_key: nil, base_url: nil)
          super()
          @api_key = api_key || default_api_key
          @base_url = base_url || default_base_url

          @conn = Cosmos::Llm::HttpClient.new(url: @base_url)
        end

        # Performs a completion request to Anthropic's messages API.
        #
        # @param options [Hash] The completion options
        # @option options [String] :model The Claude model to use
        # @option options [Array<Hash>] :messages Array of message objects with role and content
        # @option options [Integer] :max_tokens Maximum number of tokens to generate (default: 1024)
        # @option options [Float] :temperature Sampling temperature between 0 and 1
        # @option options [String] :system System message to set context
        # @return [AnthropicResponse] The completion response object
        # @raise [Cosmos::Llm::AuthenticationError] If API key is invalid
        # @raise [Cosmos::Llm::RateLimitError] If rate limit is exceeded
        # @raise [Cosmos::Llm::InvalidRequestError] If request parameters are invalid
        # @raise [Cosmos::Llm::ServerError] If Anthropic's servers encounter an error
        def completion(options)
          # Convert symbol keys to strings for consistency
          options = options.transform_keys(&:to_s)

          # Ensure max_tokens is set
          options['max_tokens'] ||= 1024
          request_body = build_request_body(options)

          response = @conn.post('/v1/messages') do |req|
            req.headers['x-api-key'] = @api_key
            req.headers['anthropic-version'] = '2023-06-01'
            req.body = request_body
          end

          handle_response(response)
        end

        # Retrieves the list of available models for this provider instance.
        #
        # @return [Array<String>] The list of available Claude model names
        def models
          self.class.models
        end

        # Retrieves the list of supported Claude models.
        #
        # @return [Array<String>] Array of supported Claude model identifiers
        def self.models
          ['claude-3-5-sonnet-20240620', 'claude-3-opus-20240229', 'claude-3-haiku-20240307']
        end

        # @return [Boolean] True, indicating this provider supports streaming
        def self.stream?
          true
        end

        # Performs an embedding request (not supported by Anthropic).
        #
        # @param model [String] The model to use for generating embeddings
        # @param input [String, Array<String>] The input text(s) to embed
        # @param options [Hash] Additional options for the embedding request
        # @raise [NotImplementedError] Anthropic does not provide embedding APIs
        def embedding(model:, input:, **options)
          raise NotImplementedError, 'Anthropic does not provide embedding APIs'
        end

        # Performs a streaming completion request to Anthropic's messages API.
        #
        # @param options [Hash] The stream options (same as completion plus stream: true)
        # @yield [AnthropicStreamResponse] Yields stream response chunks as they arrive
        # @return [Object] The final response object
        # @raise [Cosmos::Llm::AuthenticationError] If API key is invalid
        # @raise [Cosmos::Llm::RateLimitError] If rate limit is exceeded
        # @raise [Cosmos::Llm::InvalidRequestError] If request parameters are invalid
        # @raise [Cosmos::Llm::ServerError] If Anthropic's servers encounter an error
        def stream(options, &block)
          options = options.transform_keys(&:to_s)
          options['stream'] = true
          request_body = build_request_body(options)

          response = @conn.post_stream('/v1/messages') do |stream|
            stream.on_chunk { |chunk| block.call(AnthropicStreamResponse.new(chunk)) }
            stream.headers['x-api-key'] = @api_key
            stream.headers['anthropic-version'] = '2023-06-01'
            stream.headers['Accept'] = 'text/event-stream'
            stream.body = request_body
          end

          handle_response(response)
        end

        # @return [Boolean] true: this provider lowers {Cosmos::Llm::Message} values itself
        def self.renders_messages?
          true
        end

        private

        # Builds the request body. Anthropic takes the system prompt as a
        # top-level field, not a message.
        #
        # When +messages+ holds {Cosmos::Llm::Message} values they are lowered
        # by {Cosmos::Llm::Wire::Anthropic}. Otherwise the hashes pass through
        # as they are, and a leading system hash is hoisted.
        #
        # @param options [Hash] string-keyed request options
        # @return [Hash] the request body
        def build_request_body(options)
          messages = options['messages']
          if Cosmos::Llm::Wire.ir?(messages)
            rendered = Cosmos::Llm::Wire::Anthropic.render(messages, model: options['model'],
                                                                     system: options['system'])
            return options.except('system').merge(rendered)
          end

          legacy_request_body(options, messages)
        end

        # The request body for legacy message hashes, which pass through as
        # they are apart from a leading system hash.
        #
        # @param options [Hash] string-keyed request options
        # @param messages [Array<Hash>, nil]
        # @return [Hash]
        def legacy_request_body(options, messages)
          system_message = nil
          messages = messages&.dup || []
          if messages.first && (messages.first['role'] || messages.first[:role]) == 'system'
            system_message = messages.first['content'] || messages.first[:content]
            messages = messages[1..] || []
          end

          request_body = options.merge('messages' => messages)
          request_body['system'] = system_message if system_message
          request_body
        end

        # Processes the API response and handles errors appropriately.
        #
        # @param response [Faraday::Response] The HTTP response from the API
        # @return [AnthropicResponse] An instance of AnthropicResponse for successful responses
        # @raise [Cosmos::Llm::AuthenticationError] For 401 responses
        # @raise [Cosmos::Llm::RateLimitError] For 429 responses
        # @raise [Cosmos::Llm::InvalidRequestError] For 4xx client errors
        # @raise [Cosmos::Llm::ServerError] For 5xx server errors
        # @raise [Cosmos::Llm::APIError] For unexpected status codes
        def handle_response(response)
          case response.status
          when 200..299
            AnthropicResponse.new(response.body)
          when 401
            raise Cosmos::Llm::AuthenticationError, parse_error_message(response)
          when 429
            raise Cosmos::Llm::RateLimitError, parse_error_message(response)
          when 400..499
            raise Cosmos::Llm::InvalidRequestError, parse_error_message(response)
          when 500..599
            raise Cosmos::Llm::ServerError, parse_error_message(response)
          else
            raise Cosmos::Llm::APIError, "Unexpected response code: #{response.status}"
          end
        end

        # Extracts and formats error messages from API error responses.
        #
        # @param response [Faraday::Response] The error response from the API
        # @return [String] The formatted error message
        def parse_error_message(response)
          body = begin
            JSON.parse(response.body)
          rescue StandardError
            nil
          end
          message = body&.dig('error', 'message') || response.body
          "#{response.status} Error: #{message}"
        end

        # Response object for Anthropic messages API responses.
        #
        # This class wraps the raw response from Anthropic's messages endpoint
        # and provides a consistent interface for accessing content and metadata.
        class AnthropicResponse
          attr_reader :raw_response

          def initialize(response)
            @raw_response = response
          end

          def choices
            [AnthropicChoice.new(@raw_response)]
          end

          def usage
            @raw_response['usage']
          end

          def tool_use?
            choices.first.tool_use?
          end

          # Provider-neutral assistant text.
          def text
            choices.first.message.content
          end

          # Top-level, provider-neutral tool calls: array of flat
          # { 'id', 'name', 'input' } hashes with 'input' already PARSED into
          # a Hash. This is the one most callers want, and matches the
          # Google/OpenAI neutral shape.
          #
          # NOTE: this is a *different* shape from
          # AnthropicMessage#tool_calls (i.e. response.choices.first.message.tool_calls),
          # which returns OpenAI-function-call-shaped hashes
          # ({ 'id', 'type', 'function' => { 'name', 'arguments' } }) with
          # 'arguments' as a JSON-encoded STRING, not a parsed Hash. Same
          # method name, different contract — prefer this top-level method
          # unless you specifically need the OpenAI-function-call shape.
          def tool_calls
            (@raw_response['content'] || [])
              .select { |block| block['type'] == 'tool_use' }
              .map do |block|
                {
                  'id'    => block['id'],
                  'name'  => block['name'],
                  'input' => block['input'] || {}
                }
              end
          end

          # The response as a provider-neutral assistant message, every block
          # kept in order (thinking included) so the turn can be replayed.
          #
          # @return [Cosmos::Llm::Message]
          def to_message
            @to_message ||= Cosmos::Llm::Wire::Anthropic.parse(@raw_response)
          end

          def to_s
            choices.map(&:to_s).join(' ')
          end
        end

        # Represents a single choice in an Anthropic messages response.
        #
        # Anthropic typically returns only one choice, containing the assistant's message.
        class AnthropicChoice
          attr_reader :message, :stop_reason

          def initialize(response)
            @message = AnthropicMessage.new(response)
            @stop_reason = response['stop_reason']
          end

          def tool_use?
            @stop_reason == 'tool_use'
          end

          def to_s
            @message.to_s
          end
        end

        # Represents a message in an Anthropic conversation.
        #
        # Messages have a role (user, assistant) and content composed of text blocks
        # and potentially tool use blocks.
        class AnthropicMessage
          # @!attribute [r] tool_calls
          #   OpenAI-function-call-shaped tool calls: array of
          #   { 'id', 'type' => 'function', 'function' => { 'name', 'arguments' } }
          #   hashes, with 'arguments' JSON-STRING-encoded (not parsed).
          #
          #   NOTE: this is a *different* shape from the top-level
          #   AnthropicResponse#tool_calls (i.e. response.tool_calls), which
          #   returns flat { 'id', 'name', 'input' } hashes with 'input'
          #   already parsed into a Hash. Same method name, different
          #   contract — most callers want AnthropicResponse#tool_calls
          #   instead of this one.
          #   @return [Array<Hash>]
          attr_reader :role, :content, :tool_calls, :raw_content

          def initialize(response)
            @role = response['role']
            @raw_content = response['content'] || []
            @content = extract_text_content
            @tool_calls = extract_tool_calls
          end

          def to_s
            @content
          end

          private

          def extract_text_content
            @raw_content
              .select { |block| block['type'] == 'text' }
              .map { |block| block['text'] }
              .join(' ')
          end

          def extract_tool_calls
            @raw_content
              .select { |block| block['type'] == 'tool_use' }
              .map do |block|
                {
                  'id' => block['id'],
                  'type' => 'function',
                  'function' => {
                    'name' => block['name'],
                    'arguments' => JSON.generate(block['input'])
                  }
                }
              end
          end
        end

        # Response object for streaming Anthropic messages chunks.
        #
        # This wraps individual chunks from the Server-Sent Events stream,
        # providing access to the incremental content updates.
        class AnthropicStreamResponse
          attr_reader :choices, :type

          def initialize(parsed)
            @type = parsed['type']
            @choices = case @type
                       when 'content_block_delta'
                         [AnthropicStreamChoice.new(parsed)]
                       else
                         []
                       end
          end

          def to_s
            @choices.map(&:to_s).join(' ')
          end
        end

        # Represents a single choice in a streaming Anthropic response chunk.
        #
        # Contains the delta (incremental content) for the choice.
        class AnthropicStreamChoice
          attr_reader :delta

          def initialize(event)
            @delta = AnthropicStreamDelta.new(event['delta'])
          end

          def to_s
            @delta.to_s
          end
        end

        # Represents the incremental content delta in a streaming response.
        #
        # Contains the type and text content of the delta.
        class AnthropicStreamDelta
          attr_reader :type, :text

          def initialize(delta)
            @type = delta['type']
            @text = delta['text']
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
