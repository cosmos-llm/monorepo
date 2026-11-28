# frozen_string_literal: true

require 'cosmos/llm/protocol'

module Cosmos
  module Llm
    module Protocols
      # The Hugging Face Inference API: +POST models/<model>+.
      #
      # The model goes in the path (+gpt2+ when none is given), and the body
      # is the rest of the options as given. {Message} values are lowered to
      # chat-completions hashes by the client first.
      class HuggingfaceInference < Protocol
        DEFAULT_MODEL = 'gpt2'

        def self.operations = %i[chat stream embed]
        def self.renders_messages? = false
        def self.label = 'Hugging Face Inference'

        def render_chat(request, stream: false, **)
          body = request.to_options.except('model')
          body['stream'] = true if stream
          body
        end

        def chat_path(model, **) = "models/#{model || DEFAULT_MODEL}"

        def wrap_chat(body, **) = (@response_class || Response).new(body)

        def wrap_stream_event(event) = StreamResponse.new(event)

        # The feature-extraction endpoint has no way to ask for fewer
        # dimensions, and the text-generation one takes no tools and no
        # top-level system prompt.
        def rejected_options(operation)
          case operation
          when :embed then %w[dimensions]
          when :chat, :stream then %w[tools tool_choice system]
          else []
          end
        end

        def render_embed(input:, **options) = { inputs: input, **options.except(:model) }

        def embed_path(model, **) = "models/#{model}"

        def wrap_embed(body) = EmbeddingResponse.new(body)

        # The API's +error+ text as it is, or +"HTTP <status>"+.
        def error_message(response)
          body = response.body
          (body.is_a?(Hash) && body['error']) || "HTTP #{response.status}"
        end

        # A text-generation response.
        class Response
          attr_reader :raw_response

          def initialize(response)
            @raw_response = response
          end

          def choices
            [Choice.new(@raw_response)]
          end

          def to_s
            choices.map(&:to_s).join(' ')
          end
        end

        # The +generated_text+ of a {Response}.
        class Choice
          attr_reader :text

          def initialize(choice)
            @text = choice['generated_text']
          end

          def to_s
            @text
          end
        end

        # A feature-extraction response: a vector, or one per input.
        class EmbeddingResponse
          include EmbeddingResult

          attr_reader :embedding, :embeddings, :raw_response

          def initialize(data)
            @raw_response = data
            @embeddings = data.is_a?(Array) && data.first.is_a?(Array) ? data : [data]
            @embedding = @embeddings.first
          end

          # @return [Array] the body as it came, as before
          def to_a = @raw_response
        end

        # One streamed token.
        class StreamResponse
          attr_reader :token

          def initialize(parsed)
            @token = StreamToken.new(parsed)
          end

          def to_s
            @token.to_s
          end
        end

        # The token of a {StreamResponse}.
        class StreamToken
          attr_reader :text

          def initialize(token)
            @text = token['token']['text']
          end

          def to_s
            @text || ''
          end
        end

        # @return [Hash{String => Class}]
        def self.legacy_classes
          { 'Response' => Response, 'Choice' => Choice, 'EmbeddingResponse' => EmbeddingResponse,
            'StreamResponse' => StreamResponse, 'StreamToken' => StreamToken }
        end
      end
    end
  end
end
