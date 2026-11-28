# frozen_string_literal: true

require 'json'
require 'cosmos/llm/protocol'
require 'cosmos/llm/usage'
require 'cosmos/llm/embedding'
require 'cosmos/llm/providers/chat_completions_response'
require 'cosmos/llm/protocols/anthropic_messages'
require 'cosmos/llm/providers/embedding_vectors'

module Cosmos
  module Llm
    module Protocols
      # OpenAI chat completions, which OpenAI and every OpenAI-compatible
      # provider speak (Groq, DeepSeek, Fireworks, Together, xAI, Perplexity,
      # Mistral, OpenRouter, OpenCode Zen, Isoquant, Azure OpenAI).
      #
      # Lowering of {Message} values:
      #
      # - A tool result becomes a +role: 'tool'+ message with +tool_call_id+.
      #   Tool messages take text only, so an image, document or audio clip
      #   in a result is replaced by a note and follows in an extra +user+
      #   message.
      # - An assistant turn's tool calls go in +tool_calls+, with
      #   +function.arguments+ as a JSON string; with no text, +content+ is
      #   +null+, as OpenAI returns it.
      # - Thinking is dropped: chat completions has nothing to replay it into.
      #   The OpenRouter flavor (+reasoning: :openrouter+) replays signed and
      #   encrypted thinking as +reasoning_details+ to the model that wrote
      #   it.
      #
      # {CompletionRequest#reasoning} becomes +reasoning_effort+ (the
      # nearest effort, for a budget). OpenRouter takes +reasoning:
      # {effort:}+ or +{max_tokens:}+, with +exclude: true+ for
      # +display: :omitted+. A field of the same name in +extra+ wins.
      #
      # Legacy hash messages and every option the IR does not name are sent
      # as they are. That includes +response_format+, which is already in this
      # protocol's shape ({ResponseSchema#to_response_format}).
      class ChatCompletions < Protocol
        PROTOCOL = 'Chat completions'
        IMAGE_NOTE = '[image attached in the next message]'
        FILE_NOTE = '[file attached in the next message]'

        def self.operations = %i[chat stream embed models]
        def self.label = PROTOCOL

        # Image types OpenAI takes.
        IMAGE_TYPES = %w[image/png image/jpeg image/webp image/gif].freeze

        # Audio types +input_audio+ takes, and the +format+ each is sent as.
        AUDIO_FORMATS = { 'audio/wav' => 'wav', 'audio/mpeg' => 'mp3' }.freeze

        # What OpenAI's chat completions take: images inline or by URL; PDF
        # documents inline or by file id (a PDF URL is fetched by the
        # client); WAV and MP3 audio inline (a URL is fetched). Other
        # documents, video and other audio are converted or refused.
        # Compatible hosts are held to the same rules.
        def self.media_support(blk)
          case blk
          when Block::Image then media_from(blk, types: IMAGE_TYPES, sources: %i[base64 url])
          when Block::Document then media_from(blk, types: %w[application/pdf], sources: %i[base64 file_id])
          else media_from(blk, types: AUDIO_FORMATS.keys, sources: %i[base64], untyped: false)
          end
        end

        # Reasoning flavors: how a request asks for reasoning.
        REASONING_FLAVORS = %i[openai openrouter].freeze

        # @param stream_usage [Boolean] whether a stream asks for usage on its
        #   last chunk (+stream_options: { include_usage: true }+). Mistral
        #   rejects the option, so it turns this off.
        # @param reasoning [Symbol] +:openai+ (+reasoning_effort+) or
        #   +:openrouter+ (+reasoning+, and +reasoning_details+ replay)
        def initialize(stream_usage: true, reasoning: :openai, **options)
          super(**options)
          @stream_usage = stream_usage
          @reasoning = REASONING_FLAVORS.find { |f| f == reasoning } ||
                       raise(ArgumentError, "unknown reasoning flavor #{reasoning.inspect}")
        end

        # --- instance seams ------------------------------------------------

        # Any +response_format+ is sent as it is (+json_schema+,
        # +json_object+, or a provider's own type).
        def accepts_response_format?(_format) = true

        # Options are sent as they are, apart from a top-level +system+
        # (the Anthropic field), which chat completions has no place for:
        # the system prompt is a +system+ message.
        def rejected_options(operation) = %i[chat stream].include?(operation) ? %w[system] : []

        # OpenAI's error codes (+error.code+) and the class each one means.
        ERROR_CLASSES = {
          'insufficient_quota' => InsufficientQuotaError, 'billing_hard_limit_reached' => InsufficientQuotaError,
          'context_length_exceeded' => ContextLengthExceededError, 'content_filter' => ContentFilterError,
          'content_policy_violation' => ContentFilterError, 'model_not_found' => ModelNotFoundError,
          'invalid_api_key' => AuthenticationError
        }.freeze

        def error_classes = ERROR_CLASSES

        def lowers_reasoning? = true

        # @return [Hash]
        def render_chat(request, provider:, stream: false)
          body = lower_tool_choice(apply_reasoning(request.to_options, request.reasoning), request)
          body['messages'] = render_messages(request, provider) if request.ir_messages?
          return body unless stream

          body['stream'] = true
          body['stream_options'] = { 'include_usage' => true } if @stream_usage && !body.key?('stream_options')
          body['temperature'] = body['temperature'].to_f if body['temperature']
          body
        end

        def chat_path(_model, **) = 'chat/completions'

        def lowers_tool_choice? = true

        # Writes a {ToolChoice} as +tool_choice+ (+"auto"+, +"none"+,
        # +"required"+, or a function), and +parallel: false+ as
        # +parallel_tool_calls: false+.
        #
        # @param body [Hash]
        # @param request [CompletionRequest]
        # @return [Hash] +body+
        def lower_tool_choice(body, request)
          choice = take_tool_choice(body, request)
          return body unless choice

          body['tool_choice'] =
            choice.mode == :tool ? { 'type' => 'function', 'function' => { 'name' => choice.name } } : choice.mode.to_s
          body['parallel_tool_calls'] = choice.parallel unless choice.parallel.nil? || choice.mode == :none
          body
        end

        # @api private
        def render_messages(request, provider)
          openrouter = @reasoning == :openrouter
          self.class.render(request.messages, provider: provider, model: request.model,
                                              reasoning_details: openrouter, cache_parts: openrouter)
        end

        # Adds the reasoning field for +reasoning+ unless +extra+ set one.
        #
        # @param body [Hash]
        # @param reasoning [Reasoning, nil]
        # @return [Hash] +body+
        def apply_reasoning(body, reasoning)
          return body unless reasoning&.on?

          if @reasoning == :openrouter
            body['reasoning'] ||= self.class.openrouter_reasoning(reasoning)
          else
            body['reasoning_effort'] ||= reasoning.nearest_effort.to_s
          end
          body
        end

        # OpenRouter's +reasoning+ object for a setting.
        #
        # @param reasoning [Reasoning]
        # @return [Hash]
        def self.openrouter_reasoning(reasoning)
          out = if reasoning.type == :budget
                  { 'max_tokens' => reasoning.tokens }
                else
                  { 'effort' => openrouter_effort(reasoning) }
                end
          out['exclude'] = true if reasoning.display == :omitted
          out
        end

        # @api private
        def self.openrouter_effort(reasoning)
          level = reasoning.nearest_effort
          level == :max ? 'xhigh' : level.to_s
        end

        # @return [Response]
        def wrap_chat(body, provider:)
          (@response_class || Response).new(body, provider: provider)
        end

        # @return [StreamResponse]
        def wrap_stream_event(event) = StreamResponse.new(event)

        # One chunk per event: +delta.content+, reasoning
        # (+reasoning_content+ / +reasoning+) as thinking index 0,
        # +delta.tool_calls+ fragments and +finish_reason+. A usage-only
        # event (+choices: []+) gives a chunk with just +usage+.
        #
        # @return [Array<StreamChunk>]
        def parse_stream_event(event, state = {})
          state[:model] ||= event['model']
          usage = self.class.usage(event['usage'] || event.dig('x_groq', 'usage'))
          choice = Array(event['choices']).first
          return usage ? [StreamChunk.new(usage: usage)] : [] unless choice

          choice_chunk(choice, usage, state)
        end

        # @api private
        def choice_chunk(choice, usage, state)
          delta = choice['delta'] || {}
          content = delta['content']
          details = detail_deltas(delta['reasoning_details'])
          thinking = details.empty? ? reasoning_delta(delta) : details.shift
          main = StreamChunk.new(delta: content.is_a?(String) ? content : '', finish_reason: choice['finish_reason'],
                                 usage: usage, tool_calls: tool_call_deltas(delta['tool_calls'], state),
                                 thinking: thinking)
          [main, *details.map { |d| StreamChunk.new(thinking: d) }]
        end

        # +dimensions:+ and any other option go into the body as they are.
        def render_embed(model:, input:, **options) = { model: model, input: input, **options }

        def embed_path(_model, **) = 'embeddings'

        # @return [EmbeddingResponse]
        def wrap_embed(body) = EmbeddingResponse.new(body)

        def models_path = 'models'

        def parse_models(body) = Array(body['data']).map { |model| model['id'] }

        # @api private
        def tool_call_deltas(calls, state)
          Array(calls).map do |call|
            fn = call['function'] || {}
            args = fn['arguments']
            index = call['index'] || (state[:next_tool] = state.fetch(:next_tool, -1) + 1)
            ToolCallDelta.new(index: index, id: call['id'], name: fn['name'],
                              arguments: args.is_a?(Hash) ? JSON.generate(args) : args)
          end
        end

        # @api private
        def reasoning_delta(delta)
          text = delta['reasoning_content'] || delta['reasoning']
          ThinkingDelta::Text.new(index: 0, text: text) if text.is_a?(String) && !text.empty?
        end

        # OpenRouter's streamed +reasoning_details+ entries as thinking
        # deltas: text and signature for +reasoning.text+, the payload for
        # +reasoning.encrypted+. Each entry's +index+ (default 0) names its
        # block.
        #
        # @api private
        def detail_deltas(details)
          Array(details).grep(Hash).flat_map do |d|
            index = d['index'] || 0
            case d['type']
            when 'reasoning.encrypted' then [ThinkingDelta::Redacted.new(index: index, data: d['data'])]
            when 'reasoning.text', 'reasoning.summary' then detail_text_deltas(d, index)
            else []
            end
          end
        end

        # @api private
        def detail_text_deltas(detail, index)
          text = detail['text'] || detail['summary']
          out = []
          out << ThinkingDelta::Text.new(index: index, text: text) unless text.to_s.empty?
          out << ThinkingDelta::Signature.new(index: index, signature: detail['signature']) if detail['signature']
          out
        end

        # --- lowering ------------------------------------------------------

        # Renders a conversation as chat-completions +messages+.
        #
        # @param messages [Array<Message, Hash>]
        # @param provider [String] the provider slug the request goes to
        # @param model [String, nil]
        # @param reasoning_details [Boolean] replay signed and encrypted
        #   thinking as OpenRouter +reasoning_details+
        # @param cache_parts [Boolean] send a message's cache hint as
        #   +cache_control+ on its last text part, which OpenRouter passes on
        #   to Anthropic models
        # @return [Array<Hash>]
        def self.render(messages, provider: 'openai', model: nil, reasoning_details: false, cache_parts: false)
          prepare(messages, provider: provider, model: model).flat_map do |msg|
            wires = render_message(msg, reasoning_details: reasoning_details)
            add_cache_control(wires.last, msg.cache) if cache_parts && msg.cache
            wires
          end
        end

        # Puts +cache_control+ on the last text part of +wire+, turning
        # string content into one text part first.
        #
        # @api private
        def self.add_cache_control(wire, hint)
          content = wire['content']
          content = [{ 'type' => 'text', 'text' => content }] if content.is_a?(String) && !content.empty?
          return unless content.is_a?(Array)

          target = content.reverse.find { |p| p['type'] == 'text' }
          target&.store('cache_control', AnthropicMessages.cache_control(hint))
          wire['content'] = content
        end

        # @return [Array<Hash>] one or more wire messages for +msg+
        def self.render_message(msg, reasoning_details: false)
          if msg.tool_result?
            rest = msg.content.reject { |b| b.is_a?(Block::ToolResult) || thinking?(b) }
            return tool_messages(msg) + (rest.empty? ? [] : render_message(msg.with(role: :user, content: rest)))
          end

          blocks = msg.content.reject { |b| thinking?(b) }
          wire = { 'role' => msg.role.to_s, 'content' => content(blocks) }
          wire['name'] = msg.name if msg.name
          calls = msg.tool_calls
          unless calls.empty?
            wire['content'] = nil if ['', []].include?(wire['content'])
            wire['tool_calls'] = calls.map { |c| tool_call(c) }
          end
          add_reasoning_details(wire, msg) if reasoning_details
          [wire]
        end

        # Adds OpenRouter +reasoning_details+ for the signed and encrypted
        # thinking of an assistant message, in order.
        #
        # @api private
        def self.add_reasoning_details(wire, msg)
          return unless msg.role == :assistant

          details = msg.content.filter_map do |b|
            case b
            when Block::RedactedThinking then { 'type' => 'reasoning.encrypted', 'data' => b.data }
            when Block::Thinking
              { 'type' => 'reasoning.text', 'text' => b.text, 'signature' => b.signature } if b.signature
            end
          end
          wire['reasoning_details'] = details unless details.empty?
        end

        # A plain string when the blocks are all text, else content parts.
        #
        # @api private
        def self.content(blocks)
          media = blocks.reject { |b| b.is_a?(Block::Text) || b.is_a?(Block::ToolUse) }
          return blocks.grep(Block::Text).map(&:text).join if media.empty?

          blocks.filter_map do |b|
            case b
            when Block::Text then b.text.empty? ? nil : { 'type' => 'text', 'text' => b.text }
            when Block::ToolUse then nil
            else part(b)
            end
          end
        end

        # @api private
        def self.part(blk)
          case blk
          when Block::Image then image_part(blk)
          when Block::Document then file_part(blk)
          when Block::Audio then audio_part(blk)
          else unsupported!(PROTOCOL, "a #{blk.class.name.split('::').last} block here")
          end
        end

        # @api private
        def self.image_part(blk)
          src = blk.source
          unsupported_attachment!(PROTOCOL, blk, 'an image by file id') if src.kind == :file_id
          unsupported_attachment!(PROTOCOL, blk, "a #{src.media_type} image") if media_support(blk) == :unsupported

          url = src.kind == :base64 ? data_url(src.media_type, src.data) : src.url
          { 'type' => 'image_url', 'image_url' => { 'url' => url } }
        end

        # @api private
        def self.file_part(blk)
          src = blk.source
          case media_support(blk)
          when :fetch then unsupported_attachment!(PROTOCOL, blk, 'a document by URL')
          when :unsupported then unsupported_attachment!(PROTOCOL, blk, "a #{blk.media_type} document")
          end

          file = if src.kind == :base64
                   { 'file_data' => data_url(blk.media_type, src.data) }
                 else
                   { 'file_id' => src.file_id }
                 end
          file['filename'] = blk.filename if blk.filename
          { 'type' => 'file', 'file' => file }
        end

        # @api private
        def self.audio_part(blk)
          unsupported_attachment!(PROTOCOL, blk, 'audio that is not inline base64') unless blk.source.kind == :base64
          format = AUDIO_FORMATS[Attachment::MimeType.normalize(blk.media_type)]
          unsupported_attachment!(PROTOCOL, blk, "#{blk.media_type || 'untyped'} audio") unless format

          { 'type' => 'input_audio', 'input_audio' => { 'data' => blk.source.data, 'format' => format } }
        end

        # @api private
        def self.tool_call(call)
          { 'id' => call.id, 'type' => 'function',
            'function' => { 'name' => call.name, 'arguments' => JSON.generate(Block.canonical(call.input)) } }
        end

        # The +tool+ messages for a result message, plus a +user+ message
        # carrying any images the results held.
        #
        # @api private
        def self.tool_messages(msg)
          results = msg.tool_results
          if results.empty?
            raise InvalidRequestError, 'a tool message needs a tool result to name its call; ' \
                                       'build it with Message.tool_result'
          end

          moved = results.flat_map { |result| attachments(result) }
          out = results.map { |result| tool_message(result, msg.name) }
          return out if moved.empty?

          lead = moved.all?(Block::Image) ? 'Image from the tool result above:' : 'Files from the tool results above:'
          out + [{ 'role' => 'user', 'content' => [{ 'type' => 'text', 'text' => lead }, *moved.map { |b| part(b) }] }]
        end

        # The images, documents and audio in a result, which a +tool+
        # message cannot hold.
        #
        # @api private
        def self.attachments(result)
          result.content.select { |b| Attachment::Preparer.media?(b) }
        end

        # One +tool+ message: the result's text, with a note when its
        # attachments follow in the next message.
        #
        # @api private
        def self.tool_message(result, name)
          held = attachments(result)
          text = result.text
          text = [text, held.all?(Block::Image) ? IMAGE_NOTE : FILE_NOTE].reject(&:empty?).join("\n") unless held.empty?
          wire = { 'role' => 'tool', 'tool_call_id' => result.tool_use_id, 'content' => text }
          wire['name'] = name if name
          wire
        end

        # Parses a chat-completions response body into an assistant {Message}.
        #
        # Reasoning text that some providers return (+reasoning_content+ from
        # DeepSeek, +reasoning+ from OpenRouter) becomes a leading thinking
        # block. Tool calls get our own ids; the provider's id is kept as
        # +provider_id+.
        #
        # @param body [Hash] the parsed response
        # @param provider [String, nil] the provider slug, recorded in +meta+ and +origin+
        # @return [Message]
        def self.parse(body, provider: nil)
          choice = body.dig('choices', 0) || {}
          message = choice['message'] || {}
          origin = { provider: provider, model: body['model'] }
          content = details_blocks(message['reasoning_details'], origin)
          reasoning = message['reasoning_content'] || message['reasoning']
          if content.empty? && reasoning.is_a?(String) && !reasoning.empty?
            content << Block::Thinking.new(text: reasoning, origin: origin)
          end
          text = message['content']
          content << Block::Text.new(text: text) if text.is_a?(String) && !text.empty?
          (message['tool_calls'] || []).each do |call|
            fn = call['function'] || {}
            content << Block::ToolUse.new(name: fn['name'], input: parse_arguments(fn['arguments']),
                                          provider_id: call['id'])
          end
          Message.new(role: :assistant, content: content,
                      meta: { finish_reason: choice['finish_reason'], usage: usage(body['usage']), model: body['model'],
                              provider: provider, raw: body }.compact)
        end

        # Thinking blocks from OpenRouter's +reasoning_details+:
        # +reasoning.text+ (with its signature) and +reasoning.summary+ are
        # thinking, +reasoning.encrypted+ is redacted thinking. Other entries
        # are left out.
        #
        # @api private
        def self.details_blocks(details, origin)
          Array(details).grep(Hash).filter_map do |d|
            case d['type']
            when 'reasoning.encrypted' then Block::RedactedThinking.new(data: d['data'], origin: origin)
            when 'reasoning.text', 'reasoning.summary'
              Block::Thinking.new(text: d['text'] || d['summary'], signature: d['signature'], origin: origin)
            end
          end
        end

        # Maps a chat-completions +usage+ block to {Usage}.
        #
        # +prompt_tokens+ already includes cached input here (inclusive
        # accounting). Cache reads come from +prompt_tokens_details+ (or
        # DeepSeek's +prompt_cache_hit_tokens+), reasoning from
        # +completion_tokens_details+. The charged cost is OpenRouter's
        # +cost+ or xAI's +cost_in_usd_ticks+; absent, it is nil.
        #
        # @param raw [Hash, nil]
        # @return [Usage, nil]
        def self.usage(raw)
          return nil unless raw.is_a?(Hash) && !raw.empty?

          input = raw['prompt_tokens_details'] || {}
          cost = charged_cost(raw)
          Usage.new(prompt_tokens: raw['prompt_tokens'], completion_tokens: raw['completion_tokens'],
                    total_tokens: raw['total_tokens'],
                    cache_read_tokens: input['cached_tokens'] || raw['prompt_cache_hit_tokens'],
                    cache_write_tokens: input['cache_write_tokens'],
                    reasoning_tokens: raw.dig('completion_tokens_details', 'reasoning_tokens'),
                    cost: cost, accounting: :inclusive, source: :provider,
                    cost_status: cost ? CostStatus.available : CostStatus.unpriced(:not_reported))
        end

        # @api private
        def self.charged_cost(raw)
          ticks = raw['cost_in_usd_ticks']
          raw['cost'] || (ticks && (ticks * XAI_USD_PER_TICK))
        end

        # xAI reports its charge in ticks of 1e-10 USD.
        XAI_USD_PER_TICK = 1e-10

        # --- response objects ----------------------------------------------

        # A chat-completions response: +choices+ in the OpenAI shape, plus the
        # provider-neutral readers of {Providers::ChatCompletionsResponse}.
        class Response
          include Providers::ChatCompletionsResponse

          attr_reader :raw_response

          # @param response [Hash] the parsed body
          # @param provider [String, nil] the provider slug, for {#to_message}
          def initialize(response, provider: nil)
            @raw_response = response
            @provider = provider
          end

          def choices
            @raw_response['choices'].map { |choice| Choice.new(choice) }
          end

          def data
            @raw_response['data']
          end

          def embedding
            @raw_response['embedding'] || first_embedding
          end

          def to_s
            choices.map(&:to_s).join(' ')
          end

          def to_h
            @raw_response.dup
          end

          private

          def first_embedding
            data = @raw_response['data']
            data.first['embedding'] if data.is_a?(Array) && data.first.is_a?(Hash)
          end
        end

        # One choice of a {Response}.
        class Choice
          attr_reader :message, :finish_reason

          def initialize(choice)
            @message = ResponseMessage.new(choice['message'])
            @finish_reason = choice['finish_reason']
          end

          def to_s
            @message.to_s
          end
        end

        # The message of a {Choice}, as the provider sent it.
        class ResponseMessage
          attr_reader :role, :content, :tool_calls, :function_call

          def initialize(message)
            @role = message['role']
            @content = message['content']
            @tool_calls = message['tool_calls']
            @function_call = message['function_call']
          end

          def to_s
            @content || ''
          end
        end

        # One server-sent event of a streamed response. A usage-only event
        # (no choices) has nil +choices+ and its +usage+ set.
        class StreamResponse
          attr_reader :choices, :usage

          def initialize(parsed)
            first = Array(parsed['choices']).first
            @choices = first && StreamChoice.new(first)
            @usage = parsed['usage']
          end

          def to_s
            @choices.to_s
          end
        end

        # The choice of a {StreamResponse}.
        class StreamChoice
          attr_reader :delta, :finish_reason

          def initialize(choice)
            @choice = [choice].flatten.first
            @delta = StreamDelta.new(@choice['delta'] || {})
            @finish_reason = @choice['finish_reason']
          end

          def to_s
            @delta.to_s
          end
        end

        # The incremental content of a {StreamChoice}.
        class StreamDelta
          attr_reader :role, :content

          def initialize(delta)
            @role = delta['role']
            @content = delta['content']
          end

          def to_s
            @content || ''
          end
        end

        # An embeddings response: one vector per input, sorted by +index+.
        class EmbeddingResponse
          include EmbeddingResult

          attr_reader :embedding, :embeddings, :raw_response

          def initialize(data)
            @raw_response = data
            @embeddings = Providers::EmbeddingVectors.from_data(data)
            @embedding = @embeddings.first
          end

          # @return [Usage, nil] input tokens (+usage.prompt_tokens+)
          def usage = ChatCompletions.usage(@raw_response['usage'])

          def response_model = @raw_response['model']
        end

        # @return [Hash{String => Class}]
        def self.legacy_classes
          { 'Response' => Response, 'Choice' => Choice, 'Message' => ResponseMessage,
            'StreamResponse' => StreamResponse, 'StreamChoice' => StreamChoice, 'StreamDelta' => StreamDelta,
            'EmbeddingResponse' => EmbeddingResponse }
        end
      end
    end
  end
end
