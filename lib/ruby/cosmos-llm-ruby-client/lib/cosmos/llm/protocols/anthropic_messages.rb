# frozen_string_literal: true

require 'json'
require 'cosmos/llm/protocol'
require 'cosmos/llm/usage'
require 'cosmos/llm/protocols/anthropic_request'

module Cosmos
  module Llm
    module Protocols
      # Anthropic Messages (+POST /v1/messages+).
      #
      # Lowering of {Message} values:
      #
      # - System messages are hoisted into the top-level +system+ field.
      # - Tool-role messages become +user+ turns of +tool_result+ blocks, and
      #   consecutive results fold into one turn. A user message right after
      #   the results joins that turn, after them.
      # - Thinking is sent only with its signature, and only to the model that
      #   wrote it ({Protocol.replayable?}).
      # - Cache hints become +cache_control+; a message's hint goes on its last
      #   block that can carry one, and {CompletionRequest#cache_tools} on the
      #   last tool. Past Anthropic's four breakpoints, the oldest message
      #   hints are dropped first, then system ones ({AnthropicRequest}).
      #   While any message carries a hint, every message is sent as a block
      #   array, so a breakpoint that moves to a later turn does not change
      #   the bytes of the turns before it.
      #
      # Legacy hash messages pass through as they are, apart from a leading
      # system hash, which is hoisted. +max_tokens+ defaults to 1024, since
      # the API requires it.
      #
      # A +json_schema+ +response_format+ ({CompletionRequest#schema}) becomes
      # +output_config.format+, Anthropic's native structured output; the
      # reply's text is then the JSON. Other +response_format+ types raise
      # {UnsupportedParameterError}.
      #
      # {CompletionRequest#reasoning} becomes +thinking+ (adaptive on Claude
      # 4.6 and later, a +budget_tokens+ budget before); see
      # {AnthropicRequest}.
      class AnthropicMessages < Protocol
        PROVIDER = 'anthropic'
        DEFAULT_MAX_TOKENS = 1024

        def self.operations = %i[chat stream]
        def self.label = 'Anthropic Messages'

        # Image types the API takes.
        IMAGE_TYPES = %w[image/jpeg image/png image/gif image/webp].freeze

        # Images in those types and PDF documents, inline, by URL or by
        # file id. No audio, video or other documents (text is converted;
        # see {Attachment::Converters}).
        def self.media_support(blk)
          case blk
          when Block::Image then media_from(blk, types: IMAGE_TYPES, sources: %i[base64 url file_id])
          when Block::Document then media_from(blk, types: %w[application/pdf], sources: %i[base64 url file_id])
          else :unsupported
          end
        end

        # --- instance seams ------------------------------------------------

        # Only +json_schema+: Messages has no schema-free JSON mode.
        def accepts_response_format?(format) = format['type'] == 'json_schema'

        # Chat-completions options Messages has no field for. The API
        # rejects unknown fields, so these raise before sending.
        REJECTED_OPTIONS = %w[frequency_penalty presence_penalty logit_bias logprobs top_logprobs n seed user
                              parallel_tool_calls stream_options reasoning_effort].freeze

        def rejected_options(operation) = %i[chat stream].include?(operation) ? REJECTED_OPTIONS : []

        # Messages' error types (+error.type+) and the class each one means.
        ERROR_CLASSES = {
          'authentication_error' => AuthenticationError, 'permission_error' => AuthenticationError,
          'billing_error' => InsufficientQuotaError, 'rate_limit_error' => RateLimitError,
          'overloaded_error' => OverloadedError, 'api_error' => ServerError,
          'not_found_error' => ResourceNotFoundError
        }.freeze

        def error_classes = ERROR_CLASSES

        def lowers_reasoning? = true

        def lowers_tool_choice? = true

        # Anthropic's +tool_choice.type+ for each {ToolChoice#mode}.
        TOOL_CHOICE_TYPES = { auto: 'auto', none: 'none', required: 'any', tool: 'tool' }.freeze

        # Writes a {ToolChoice} as +tool_choice: {type:, name:}+, and
        # +parallel: false+ as +disable_parallel_tool_use: true+.
        #
        # @param options [Hash]
        # @param request [CompletionRequest]
        # @return [Hash] +options+
        def lower_tool_choice(options, request)
          choice = take_tool_choice(options, request)
          return options unless choice

          wire = { 'type' => TOOL_CHOICE_TYPES.fetch(choice.mode), 'name' => choice.name }.compact
          wire['disable_parallel_tool_use'] = !choice.parallel unless choice.parallel.nil? || choice.mode == :none
          options['tool_choice'] = wire
          options
        end

        # @return [Hash]
        def render_chat(request, stream: false, **)
          options = request.to_options.except('response_format')
          stop = options.delete('stop')
          options['stop_sequences'] ||= Array(stop) unless stop.nil?
          options['max_tokens'] ||= DEFAULT_MAX_TOKENS
          options['stream'] = true if stream
          lower_tool_choice(options, request)
          body = request.ir_messages? ? ir_body(options) : legacy_body(options, options['messages'])
          AnthropicRequest.apply(self.class.with_output_format(body, request.schema), request)
        end

        # Adds +output_config.format+ for +schema+, keeping any other
        # +output_config+ fields (+effort+) passed through +extra+.
        #
        # @param body [Hash]
        # @param schema [ResponseSchema, nil]
        # @return [Hash] +body+
        def self.with_output_format(body, schema)
          return body unless schema

          config = body['output_config'].is_a?(Hash) ? body['output_config'] : {}
          body['output_config'] = config.merge('format' => { 'type' => 'json_schema', 'schema' => schema.schema })
          body
        end

        def chat_path(_model, **) = '/v1/messages'

        # @return [Response]
        def wrap_chat(body, **) = (@response_class || Response).new(body)

        # @return [StreamResponse]
        def wrap_stream_event(event) = StreamResponse.new(event)

        # Messages streams content as indexed blocks: +content_block_start+
        # names a block's type (and a tool call's id and name), and the
        # deltas that follow carry only the block index. Block indices are
        # mapped to dense tool-call indices, so the accumulator numbers calls
        # as chat completions does. Input-side usage from +message_start+ is
        # held until +message_delta+ reports the output.
        #
        # @return [Array<StreamChunk>]
        def parse_stream_event(event, state = {})
          case event['type']
          when 'message_start'
            state[:model] = event.dig('message', 'model')
            state[:start_usage] = event.dig('message', 'usage')
            []
          when 'content_block_start' then block_start(event['content_block'] || {}, event['index'], state)
          when 'content_block_delta' then block_delta(event['delta'] || {}, event['index'], state)
          when 'message_delta' then [message_delta(event, state)]
          else []
          end
        end

        def stream_message(acc, state, **) = super(acc, state, provider: PROVIDER)

        # @api private
        def block_start(block, index, state)
          case block['type']
          when 'tool_use' then [tool_start(block, index, state)]
          when 'redacted_thinking'
            [StreamChunk.new(thinking: ThinkingDelta::Redacted.new(index: index, data: block['data']))]
          when 'thinking' then thinking_chunks(index, block['thinking'], block['signature'])
          when 'text' then [StreamChunk.text(block['text'])].reject(&:empty?)
          else []
          end
        end

        # A +tool_use+ block names the call; its input normally follows as
        # +input_json_delta+ fragments, so an empty start input is not sent.
        #
        # @api private
        def tool_start(block, index, state)
          input = block['input']
          args = JSON.generate(input) if input.is_a?(Hash) && !input.empty?
          tool_chunk(state, index, id: block['id'], name: block['name'], arguments: args)
        end

        # @api private
        def block_delta(delta, index, state)
          case delta['type']
          when 'text_delta' then [StreamChunk.text(delta['text'])]
          when 'thinking_delta' then thinking_chunks(index, delta['thinking'], nil)
          when 'signature_delta' then thinking_chunks(index, nil, delta['signature'])
          when 'input_json_delta' then [tool_chunk(state, index, arguments: delta['partial_json'])]
          else []
          end
        end

        # @api private
        def thinking_chunks(index, text, signature)
          out = []
          out << StreamChunk.new(thinking: ThinkingDelta::Text.new(index: index, text: text)) unless text.to_s.empty?
          unless signature.to_s.empty?
            out << StreamChunk.new(thinking: ThinkingDelta::Signature.new(index: index, signature: signature))
          end
          out
        end

        # @api private
        def tool_chunk(state, block_index, **fields)
          slots = (state[:tool_slots] ||= {})
          slot = slots[block_index] ||= slots.size
          StreamChunk.new(tool_calls: [ToolCallDelta.new(index: slot, **fields)])
        end

        # @api private
        def message_delta(event, state)
          usage = event['usage'] && self.class.usage((state[:start_usage] || {}).merge(event['usage']))
          StreamChunk.new(finish_reason: event.dig('delta', 'stop_reason'), usage: usage)
        end

        # The body for {Message} values, lowered by {.render}.
        def ir_body(options)
          rendered = self.class.render(options['messages'], model: options['model'], system: options['system'])
          options.except('system').merge(rendered)
        end
        private :ir_body

        # The body for legacy message hashes, which pass through as they are
        # apart from the leading system hashes, hoisted into +system+. Two
        # or more (+Client#with_system+ before the caller's own) become one
        # block list.
        def legacy_body(options, messages)
          messages = messages || []
          leading = messages.take_while { |m| (m['role'] || m[:role]) == 'system' }
          contents = leading.map { |m| m['content'] || m[:content] }

          body = options.merge('messages' => messages.drop(leading.size))
          body['system'] = legacy_system(contents) unless contents.empty?
          body
        end

        def legacy_system(contents)
          return contents.first if contents.size == 1

          contents.flat_map { |c| c.is_a?(String) ? [{ 'type' => 'text', 'text' => c }] : Array(c) }
        end
        private :legacy_system
        private :legacy_body

        # --- lowering ------------------------------------------------------

        # Renders the request fields for a conversation.
        #
        # @param messages [Array<Message, Hash>]
        # @param model [String, nil] the model the request goes to
        # @param system [String, nil] an extra system prompt placed before any
        #   system messages (what +Client#with_system+ sets)
        # @return [Hash] +'messages'+, and +'system'+ when there is one
        def self.render(messages, model: nil, system: nil)
          msgs = prepare(messages, provider: PROVIDER, model: model)
          system_msgs, rest = msgs.partition { |m| m.role == :system }
          out = { 'messages' => render_messages(rest, as_blocks: cached?(rest)) }
          sys = render_system(system, system_msgs)
          out['system'] = sys if sys
          out
        end

        # @return [Boolean] whether any message or block carries a cache hint
        def self.cached?(messages)
          messages.any? { |m| m.cache || m.content.any? { |b| b.respond_to?(:cache) && b.cache } }
        end

        # @param messages [Array<Message>] no system messages
        # @param as_blocks [Boolean] send one text block as a block array, not a string
        # @return [Array<Hash>] wire messages
        def self.render_messages(messages, as_blocks: false)
          messages.each_with_object([]) do |msg, wire|
            if msg.role == :tool && msg.tool_results.empty?
              raise InvalidRequestError, 'Anthropic needs a tool_result block in a tool message; ' \
                                         'build it with Message.tool_result'
            end

            blocks = with_message_cache(msg.content.filter_map { |b| block(b) }, msg.cache)
            prev = wire.last
            if msg.tool_result?
              # Parallel results arrive as one turn. Fold only into a turn
              # that is itself results: Anthropic wants them first.
              if result_turn?(prev) && prev['content'].all? { |b| b['type'] == 'tool_result' }
                prev['content'].concat(blocks)
              else
                wire << { 'role' => 'user', 'content' => blocks }
              end
            elsif msg.role == :user && result_turn?(prev)
              # A user message right after the results (a loop-guard
              # reminder) joins their turn, after them, so turns alternate.
              prev['content'].concat(blocks)
            elsif !as_blocks && blocks.size == 1 && blocks[0]['type'] == 'text' && !blocks[0].key?('cache_control')
              wire << { 'role' => msg.role.to_s, 'content' => blocks[0]['text'] }
            else
              wire << { 'role' => msg.role.to_s, 'content' => blocks }
            end
          end
        end

        # Whether +turn+ is a user turn that carries tool results.
        #
        # @api private
        def self.result_turn?(turn)
          turn && turn['role'] == 'user' && turn['content'].is_a?(Array) &&
            turn['content'].any? { |b| b['type'] == 'tool_result' }
        end

        # @api private
        def self.render_system(extra, system_msgs)
          blocks = []
          blocks << { 'type' => 'text', 'text' => extra.to_s } if extra && !extra.to_s.empty?
          system_msgs.each do |msg|
            blocks.concat(with_message_cache(msg.content.filter_map { |b| block(b) }, msg.cache))
          end
          return nil if blocks.empty?
          return blocks.map { |b| b['text'] }.join("\n\n") if blocks.none? { |b| b.key?('cache_control') }

          blocks
        end

        # @api private
        def self.with_message_cache(blocks, hint)
          return blocks unless hint

          target = blocks.reverse.find { |b| !%w[thinking redacted_thinking].include?(b['type']) }
          target['cache_control'] = cache_control(hint) if target
          blocks
        end

        # @return [Hash] Anthropic's +cache_control+ for a hint
        def self.cache_control(hint)
          hint == :ephemeral_long ? { 'type' => 'ephemeral', 'ttl' => '1h' } : { 'type' => 'ephemeral' }
        end

        # Lowers one block, or returns nil for one that is not sent (empty
        # text, unsigned thinking).
        #
        # @api private
        def self.block(blk)
          case blk
          when Block::Text
            return nil if blk.text.empty?

            cached({ 'type' => 'text', 'text' => blk.text }, blk.cache)
          when Block::Image, Block::Document, Block::Audio then media(blk)
          when Block::Thinking
            return nil unless blk.signature

            { 'type' => 'thinking', 'thinking' => blk.text, 'signature' => blk.signature }
          when Block::RedactedThinking then { 'type' => 'redacted_thinking', 'data' => blk.data }
          when Block::ToolUse then { 'type' => 'tool_use', 'id' => blk.id, 'name' => blk.name, 'input' => blk.input }
          when Block::ToolResult then tool_result(blk)
          end
        end

        # @api private
        def self.media(blk)
          unless media_support(blk) == :native
            unsupported_attachment!('Anthropic', blk, blk.is_a?(Block::Audio) ? 'audio' : 'this attachment')
          end

          type = blk.is_a?(Block::Image) ? 'image' : 'document'
          cached({ 'type' => type, 'source' => source(blk.source, Attachment::Preparer.mime_type(blk)) }, blk.cache)
        end

        # @api private
        def self.cached(hash, hint)
          hint ? hash.merge('cache_control' => cache_control(hint)) : hash
        end

        # @api private
        def self.source(src, media_type = nil)
          case src.kind
          when :base64 then { 'type' => 'base64', 'media_type' => src.media_type || media_type, 'data' => src.data }
          when :url then { 'type' => 'url', 'url' => src.url }
          when :file_id then { 'type' => 'file', 'file_id' => src.file_id }
          end
        end

        # A result's content is a string when it is all text, which nearly
        # every result is, and an array of blocks otherwise.
        #
        # @api private
        def self.tool_result(blk)
          content =
            if blk.content.all?(Block::Text)
              blk.text
            else
              blk.content.filter_map { |b| block(b) }
            end
          wire = { 'type' => 'tool_result', 'tool_use_id' => blk.tool_use_id, 'content' => content }
          wire['is_error'] = true if blk.is_error
          wire
        end

        # Parses a Messages response body into an assistant {Message}.
        #
        # Every block is kept in order, thinking included, so the turn can be
        # replayed. Tool calls get our own ids; Anthropic's id is kept as
        # +provider_id+. Block types the IR has no place for yet (server tool
        # use, web search results) are left out; +meta[:raw]+ still has them.
        #
        # @param body [Hash] the parsed response
        # @return [Message]
        def self.parse(body)
          origin = { provider: PROVIDER, model: body['model'] }
          content = (body['content'] || []).filter_map do |b|
            case b['type']
            when 'text' then Block::Text.new(text: b['text'])
            when 'thinking' then Block::Thinking.new(text: b['thinking'], signature: b['signature'], origin: origin)
            when 'redacted_thinking' then Block::RedactedThinking.new(data: b['data'], origin: origin)
            when 'tool_use' then Block::ToolUse.new(name: b['name'], input: b['input'], provider_id: b['id'])
            end
          end
          Message.new(role: :assistant, content: content,
                      meta: { finish_reason: body['stop_reason'], usage: usage(body['usage']), model: body['model'],
                              provider: PROVIDER, raw: body }.compact)
        end

        # Maps a Messages +usage+ block to {Usage}.
        #
        # Anthropic's +input_tokens+ leaves out cache reads and writes
        # (additive accounting); they are added back, so +prompt_tokens+
        # counts every input token, as for every other provider. Anthropic
        # never reports what it charged.
        #
        # @param raw [Hash, nil]
        # @return [Usage, nil]
        def self.usage(raw)
          return nil unless raw.is_a?(Hash) && !raw.empty?

          read = raw['cache_read_input_tokens']
          write = raw['cache_creation_input_tokens']
          input = raw['input_tokens']
          Usage.new(prompt_tokens: input && (input + read.to_i + write.to_i), completion_tokens: raw['output_tokens'],
                    cache_read_tokens: read, cache_write_tokens: write,
                    cache_write_long_tokens: raw.dig('cache_creation', 'ephemeral_1h_input_tokens'),
                    accounting: :additive, source: :provider, cost_status: CostStatus.unpriced(:not_reported))
        end

        # --- response objects ----------------------------------------------

        # A Messages response, in the +choices+ shape callers have always
        # read, plus provider-neutral readers.
        class Response
          attr_reader :raw_response

          def initialize(response)
            @raw_response = response
          end

          def choices
            [Choice.new(@raw_response)]
          end

          # @return [Usage, nil] the normalized usage
          def usage
            AnthropicMessages.usage(raw_usage)
          end

          # @return [Hash, nil] Anthropic's own +usage+ block
          def raw_usage
            @raw_response['usage']
          end

          def tool_use?
            choices.first.tool_use?
          end

          # Provider-neutral assistant text.
          def text
            choices.first.message.content
          end

          # Top-level, provider-neutral tool calls: flat
          # +{ 'id', 'name', 'input' }+ hashes with +input+ already parsed.
          #
          # NOTE: this is a *different* shape from {ResponseMessage#tool_calls}
          # (+response.choices.first.message.tool_calls+), which returns
          # OpenAI-function-call-shaped hashes with +arguments+ as a JSON
          # string. Prefer this one unless you need that shape.
          def tool_calls
            (@raw_response['content'] || [])
              .select { |block| block['type'] == 'tool_use' }
              .map { |block| { 'id' => block['id'], 'name' => block['name'], 'input' => block['input'] || {} } }
          end

          # The response as a provider-neutral assistant message, every block
          # kept in order (thinking included) so the turn can be replayed.
          #
          # @return [Message]
          def to_message
            @to_message ||= AnthropicMessages.parse(@raw_response)
          end

          def to_s
            choices.map(&:to_s).join(' ')
          end
        end

        # The single choice of a {Response}.
        class Choice
          attr_reader :message, :stop_reason

          def initialize(response)
            @message = ResponseMessage.new(response)
            @stop_reason = response['stop_reason']
          end

          def tool_use?
            @stop_reason == 'tool_use'
          end

          def to_s
            @message.to_s
          end
        end

        # The assistant message of a {Choice}: text blocks joined, and tool
        # calls in the OpenAI function-call shape (+arguments+ a JSON string;
        # see {Response#tool_calls} for the parsed form).
        class ResponseMessage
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
            @raw_content.select { |block| block['type'] == 'text' }.map { |block| block['text'] }.join(' ')
          end

          def extract_tool_calls
            @raw_content.select { |block| block['type'] == 'tool_use' }.map do |block|
              { 'id' => block['id'], 'type' => 'function',
                'function' => { 'name' => block['name'], 'arguments' => JSON.generate(block['input']) } }
            end
          end
        end

        # One server-sent event. Only +content_block_delta+ events carry
        # choices.
        class StreamResponse
          attr_reader :choices, :type

          def initialize(parsed)
            @type = parsed['type']
            @choices = @type == 'content_block_delta' ? [StreamChoice.new(parsed)] : []
          end

          def to_s
            @choices.map(&:to_s).join(' ')
          end
        end

        # The choice of a {StreamResponse}.
        class StreamChoice
          attr_reader :delta

          def initialize(event)
            @delta = StreamDelta.new(event['delta'])
          end

          def to_s
            @delta.to_s
          end
        end

        # The delta of a {StreamChoice}.
        class StreamDelta
          attr_reader :type, :text

          def initialize(delta)
            @type = delta['type']
            @text = delta['text']
          end

          def to_s
            @text || ''
          end
        end

        # @return [Hash{String => Class}]
        def self.legacy_classes
          { 'Response' => Response, 'Choice' => Choice, 'Message' => ResponseMessage,
            'StreamResponse' => StreamResponse, 'StreamChoice' => StreamChoice, 'StreamDelta' => StreamDelta }
        end
      end
    end
  end
end
