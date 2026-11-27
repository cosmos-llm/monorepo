# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Providers
      # Provider-neutral readers for OpenAI chat-completions responses.
      #
      # Included by every provider whose API returns the chat-completions shape
      # (+choices[0].message+ with optional +tool_calls+, plus +usage+). The
      # including class must set +@raw_response+ to the parsed response body.
      # These are the readers Tool::Loop relies on: +text+, +tool_use?+,
      # +tool_calls+ and +usage+.
      module ChatCompletionsResponse
        # @return [String] the assistant's text, or an empty string
        def text
          message['content'] || ''
        end

        # @return [Boolean] whether the model asked to call tools
        def tool_use?
          @raw_response.dig('choices', 0, 'finish_reason') == 'tool_calls' || !raw_tool_calls.empty?
        end

        # @return [Array<Hash>] +{ 'id', 'name', 'input' }+ per call, with +input+
        #   parsed from the JSON-string +arguments+
        def tool_calls
          raw_tool_calls.map do |call|
            fn = call['function'] || {}
            { 'id' => call['id'], 'name' => fn['name'], 'input' => parse_arguments(fn['arguments']) }
          end
        end

        # The response as a provider-neutral assistant message. Tool calls get
        # our own ids, with the provider's kept as +provider_id+.
        #
        # @return [Cosmos::Llm::Message]
        def to_message
          @to_message ||= Cosmos::Llm::Protocols::ChatCompletions.parse(@raw_response, provider: provider_slug)
        end

        # @return [Cosmos::Llm::Usage, nil] the normalized usage
        def usage
          Cosmos::Llm::Protocols::ChatCompletions.usage(raw_usage)
        end

        # @return [Hash, nil] the provider's own +usage+ block
        def raw_usage
          @raw_response['usage']
        end

        private

        # The slug the response was made with, or else that of the provider
        # class this response class is nested in.
        def provider_slug
          @provider || self.class.name.to_s.split('::')[-2]&.downcase
        end

        def message
          @raw_response.dig('choices', 0, 'message') || {}
        end

        def raw_tool_calls
          message['tool_calls'] || []
        end

        def parse_arguments(args)
          return args || {} unless args.is_a?(String)
          return {} if args.strip.empty?

          JSON.parse(args)
        rescue JSON::ParserError
          {}
        end
      end
    end
  end
end
