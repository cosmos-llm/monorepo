# frozen_string_literal: true

require 'cosmos/llm/protocol'
require 'cosmos/llm/usage'

module Cosmos
  module Llm
    module Protocols
      # Cohere v2 +chat+ and +embed+.
      #
      # The request body is the options as given, with +top_p+, +top_k+ and
      # +stop+ renamed to v2's +p+, +k+ and +stop_sequences+; {Message}
      # values are lowered to chat-completions hashes by the client first
      # ({.renders_messages?} is false), which v2 chat accepts.
      class CohereChat < Protocol
        def self.operations = %i[chat stream embed models]
        def self.renders_messages? = false
        def self.label = 'Cohere chat'

        # Chat-completions names v2 chat spells differently.
        RENAMED_OPTIONS = { 'top_p' => 'p', 'top_k' => 'k', 'stop' => 'stop_sequences' }.freeze

        def render_chat(request, stream: false, **)
          body = lower_tool_choice(request.to_options, request)
          RENAMED_OPTIONS.each do |from, to|
            value = body.delete(from)
            body[to] ||= to == 'stop_sequences' ? Array(value) : value unless value.nil?
          end
          body['stream'] = true if stream
          body
        end

        def lowers_tool_choice? = true

        # v2 chat has no way to force one named tool.
        def rejects_tool_choice?(choice) = choice.mode == :tool

        # Writes a {ToolChoice} as v2's +tool_choice+: +"NONE"+ or
        # +"REQUIRED"+, and nothing for +:auto+ (the default). v2 has no
        # parallel-calls switch; the chat's call cap stands in for it.
        #
        # @param body [Hash]
        # @param request [CompletionRequest]
        # @return [Hash] +body+
        def lower_tool_choice(body, request)
          choice = take_tool_choice(body, request)
          body['tool_choice'] = choice.mode.to_s.upcase if choice && %i[none required].include?(choice.mode)
          body
        end

        # v2 chat takes the system prompt as a +system+ message only.
        def rejected_options(operation) = %i[chat stream].include?(operation) ? %w[system] : []

        def chat_path(_model, **) = 'chat'

        def wrap_chat(body, **) = (@response_class || Response).new(body)

        def wrap_stream_event(event) = StreamResponse.new(event)

        # +dimensions:+ is sent as +output_dimension+ (Embed v4). Float
        # vectors are asked for, since those are the ones read back.
        def render_embed(model:, input:, dimensions: nil, **options)
          body = { model: model, texts: Array(input), input_type: 'search_document', embedding_types: ['float'] }
          body[:output_dimension] = dimensions if dimensions
          body.merge(options)
        end

        def embed_path(_model, **) = 'embed'

        def wrap_embed(body) = EmbeddingResponse.new(body)

        # The model list is a v1 endpoint, one level up from the v2 base URL.
        def models_path = '../v1/models'

        def parse_models(body) = body['models']&.map { |model| model['name'] }

        def error_text(body) = body['message']

        # Maps a v2 +usage+ block to {Usage}: the +tokens+ the model saw,
        # else the +billed_units+.
        #
        # @param raw [Hash, nil]
        # @return [Usage, nil]
        def self.usage(raw)
          return nil unless raw.is_a?(Hash)

          counts = raw['tokens'] || raw['billed_units']
          return nil unless counts.is_a?(Hash) && !counts.empty?

          Usage.new(prompt_tokens: counts['input_tokens'], completion_tokens: counts['output_tokens'],
                    accounting: :inclusive, source: :provider, cost_status: CostStatus.unpriced(:not_reported))
        end

        # A chat response: one choice per content item.
        class Response
          attr_reader :raw_response

          def initialize(response)
            @raw_response = response
          end

          # @return [Usage, nil] the normalized usage
          def usage = CohereChat.usage(raw_usage)

          # @return [Hash, nil] Cohere's own +usage+ block
          def raw_usage = @raw_response.is_a?(Hash) ? @raw_response['usage'] : nil

          def choices
            @raw_response.dig('message', 'content')&.map { |generation| Choice.new(generation) } || []
          end

          def to_s
            choices.map(&:to_s).join(' ')
          end
        end

        # One content item of a {Response}.
        class Choice
          attr_reader :text

          def initialize(generation)
            @text = generation['text']
          end

          def to_s
            @text
          end
        end

        # An +embed+ response: the +float+ vectors, one per input.
        class EmbeddingResponse
          include EmbeddingResult

          attr_reader :embedding, :embeddings, :raw_response

          def initialize(data)
            @raw_response = data
            @embeddings = data.dig('embeddings', 'float') || []
            @embedding = @embeddings.first
          end

          # @return [Usage, nil] the billed input tokens (+meta.billed_units+)
          def usage = CohereChat.usage(@raw_response['meta'])
        end

        # One server-sent event.
        class StreamResponse
          attr_reader :choices

          def initialize(parsed)
            @choices = [StreamChoice.new(parsed['delta'])]
          end

          def to_s
            @choices.map(&:to_s).join(' ')
          end
        end

        # The choice of a {StreamResponse}.
        class StreamChoice
          attr_reader :delta

          def initialize(delta)
            @delta = StreamDelta.new(delta)
          end

          def to_s
            @delta.to_s
          end
        end

        # The text delta of a {StreamChoice}.
        class StreamDelta
          attr_reader :text

          def initialize(delta)
            @text = delta['text']
          end

          def to_s
            @text || ''
          end
        end

        # @return [Hash{String => Class}]
        def self.legacy_classes
          { 'Response' => Response, 'Choice' => Choice, 'EmbeddingResponse' => EmbeddingResponse,
            'StreamResponse' => StreamResponse, 'StreamChoice' => StreamChoice, 'StreamDelta' => StreamDelta }
        end
      end
    end
  end
end
