# frozen_string_literal: true

require 'json'
require 'cosmos/llm/protocol'
require 'cosmos/llm/usage'

module Cosmos
  module Llm
    module Protocols
      # Google Gemini +generateContent+ / +streamGenerateContent+.
      #
      # Lowering of {Message} values:
      #
      # - System messages become +systemInstruction+.
      # - +assistant+ is +model+; tool results go in a +user+ turn as
      #   +functionResponse+ parts, named after the function that was called
      #   (looked up from the matching tool call). A user message right after
      #   the responses joins their turn.
      # - Images, documents and audio become +inlineData+ (base64) or
      #   +fileData+ (URL or uploaded file).
      # - Thinking is dropped. Replaying Gemini thought signatures is not
      #   handled yet (-1060).
      #
      # Legacy hash messages are translated too: string content, and
      # Anthropic +tool_use+ / +tool_result+ blocks.
      # Tools become +functionDeclarations+ with the schema trimmed to the
      # keys Gemini accepts; sampling options go in +generationConfig+. Other
      # options are not sent, and +stop+ and +tool_choice+, which the
      # request has no field for here, raise {UnsupportedParameterError}.
      #
      # A +response_format+ becomes +generationConfig.responseMimeType+
      # (+application/json+) plus, for +json_schema+, +responseSchema+, with
      # the schema trimmed as tool schemas are. Other types raise.
      class Gemini < Protocol
        PROVIDER = 'google'
        SCHEMA_KEYS = %w[type description properties required items enum format nullable].freeze

        def self.operations = %i[chat stream embed]
        def self.label = 'Gemini'

        def rejected_options(operation)
          %i[chat stream].include?(operation) ? %w[stop tool_choice] : []
        end

        # --- instance seams ------------------------------------------------

        def accepts_response_format?(format) = %w[json_schema json_object].include?(format['type'])

        # @return [Hash]
        def render_chat(request, **)
          messages = request.messages
          body = if request.ir_messages?
                   rendered = self.class.render(messages, model: request.model)
                   { contents: rendered['contents'], systemInstruction: rendered['systemInstruction'] }.compact
                 else
                   legacy_contents(messages)
                 end

          tools = transform_tools(request.tools)
          body[:tools] = tools if tools

          config = { temperature: request.temperature, maxOutputTokens: request.max_tokens, topP: request.top_p,
                     topK: request.extra['top_k'] }.compact.merge(output_format(request))
          body[:generationConfig] = config unless config.empty?
          body
        end

        # The +generationConfig+ fields for the request's +response_format+.
        #
        # @param request [CompletionRequest]
        # @return [Hash]
        def output_format(request)
          format = request.response_format
          return {} unless format.is_a?(Hash) && accepts_response_format?(format)

          schema = request.schema
          out = { responseMimeType: 'application/json' }
          out[:responseSchema] = sanitize_schema(schema.schema) if schema
          out
        end

        def chat_path(model, stream: false)
          "/v1beta/models/#{model}:#{stream ? 'streamGenerateContent' : 'generateContent'}"
        end

        def chat_query(stream: false) = stream ? { 'alt' => 'sse' } : {}

        # @return [Response]
        def wrap_chat(body, **) = (@response_class || Response).new(body)

        # @return [StreamResponse]
        def wrap_stream_event(event) = StreamResponse.new(event)

        # Each event is a partial +generateContent+ response. Text parts are
        # text, thought parts thinking (index 0, with +thoughtSignature+),
        # and a +functionCall+ arrives whole, as one tool-call fragment.
        # +usageMetadata+ is cumulative; the last one wins.
        #
        # @return [Array<StreamChunk>]
        def parse_stream_event(event, state = {})
          state[:model] ||= event['modelVersion']
          candidate = event.dig('candidates', 0) || {}
          chunks = Array(candidate.dig('content', 'parts')).flat_map { |part| part_chunks(part, state) }
          finish = candidate['finishReason']
          usage = self.class.usage(event['usageMetadata'])
          chunks << StreamChunk.new(finish_reason: finish, usage: usage) if finish || usage
          chunks
        end

        def stream_message(acc, state, **) = super(acc, state, provider: PROVIDER)

        # @api private
        def part_chunks(part, state)
          return [] unless part.is_a?(Hash)
          return [call_chunk(part['functionCall'], state)] if part['functionCall']
          return thought_chunks(part) if part['thought'] && part['text']

          [StreamChunk.text(part['text'].to_s)].reject(&:empty?)
        end

        # A +functionCall+ arrives whole: one fragment with all the arguments.
        #
        # @api private
        def call_chunk(call, state)
          index = state[:tools] = state.fetch(:tools, -1) + 1
          StreamChunk.new(tool_calls: [ToolCallDelta.new(index: index, id: call['id'], name: call['name'],
                                                         arguments: JSON.generate(call['args'] || {}))])
        end

        # @api private
        def thought_chunks(part)
          out = [StreamChunk.new(thinking: ThinkingDelta::Text.new(index: 0, text: part['text']))]
          signature = part['thoughtSignature']
          out << StreamChunk.new(thinking: ThinkingDelta::Signature.new(index: 0, signature: signature)) if signature
          out
        end

        # Embedding options and the +embedContent+ fields they become.
        EMBED_OPTIONS = { dimensions: :outputDimensionality, task_type: :taskType, title: :title }.freeze

        # One input goes to +embedContent+; an Array goes to
        # +batchEmbedContents+, one request per input. +dimensions:+,
        # +task_type:+ and +title:+ are lowered; any other option raises
        # {UnsupportedParameterError}.
        #
        # @return [Hash]
        def render_embed(model:, input:, **options)
          fields = embed_fields(options)
          return { content: embed_content(input), **fields } unless input.is_a?(Array)

          name = "models/#{embed_model(model)}"
          { requests: input.map { |text| { model: name, content: embed_content(text), **fields } } }
        end

        def embed_path(model, batch: false, **)
          "/v1beta/models/#{embed_model(model)}:#{batch ? 'batchEmbedContents' : 'embedContent'}"
        end

        # @return [EmbeddingResponse]
        def wrap_embed(body) = EmbeddingResponse.new(body)

        # --- legacy hash translation ---------------------------------------

        # @api private
        def legacy_contents(messages)
          system_messages = messages.select { |m| symbolic(m, :role) == 'system' }
          conversation = messages.reject { |m| symbolic(m, :role) == 'system' }

          body = {
            contents: conversation.map do |msg|
              { role: symbolic(msg, :role) == 'assistant' ? 'model' : 'user',
                parts: content_to_parts(symbolic(msg, :content)) }
            end
          }
          if system_messages.any?
            body[:systemInstruction] = {
              parts: [{ text: system_messages.map { |m| text_of(symbolic(m, :content)) }.join("\n") }]
            }
          end
          body
        end

        # @api private
        def transform_tools(tools)
          return nil if tools.nil? || tools.empty?

          declarations = tools.map do |tool|
            schema = symbolic(tool, :input_schema) || symbolic(tool, :parameters)
            decl = { name: symbolic(tool, :name) }
            description = symbolic(tool, :description)
            decl[:description] = description if description
            decl[:parameters] = sanitize_schema(schema) if schema && !schema_empty?(schema)
            decl
          end
          [{ functionDeclarations: declarations }]
        end

        # --- lowering ------------------------------------------------------

        # Renders the request fields for a conversation.
        #
        # @param messages [Array<Message, Hash>]
        # @param model [String, nil]
        # @return [Hash] +'contents'+, and +'systemInstruction'+ when there is one
        def self.render(messages, model: nil)
          msgs = prepare(messages, provider: PROVIDER, model: model)
          system_msgs, rest = msgs.partition { |m| m.role == :system }
          names = rest.flat_map(&:tool_calls).to_h { |c| [c.id, c.name] }
          out = { 'contents' => contents(rest, names) }
          unless system_msgs.empty?
            out['systemInstruction'] = { 'parts' => [{ 'text' => system_msgs.map(&:text).join("\n") }] }
          end
          out
        end

        # @api private
        def self.contents(messages, names)
          messages.each_with_object([]) do |msg, wire|
            parts = msg.content.filter_map { |b| part(b, names, msg.name) }
            next if parts.empty?

            if joins_responses?(wire.last, msg)
              wire.last['parts'].concat(parts)
            else
              wire << { 'role' => msg.role == :assistant ? 'model' : 'user', 'parts' => parts }
            end
          end
        end

        # Whether +msg+ goes into +prev+, a user turn of function responses.
        # Parallel responses belong in one turn. A user message right after
        # them (a loop-guard reminder) joins that turn too, after the
        # responses, since Gemini wants turns to alternate.
        #
        # @api private
        def self.joins_responses?(prev, msg)
          return false unless prev && prev['role'] == 'user' && msg.role != :assistant

          responses = prev['parts'].map { |p| p.key?('functionResponse') }
          return false unless responses.any?

          msg.tool_result? ? responses.all? : true
        end

        # @api private
        def self.part(blk, names, fallback_name)
          case blk
          when Block::Text then blk.text.empty? ? nil : { 'text' => blk.text }
          when Block::Image then media(blk.source, blk.source.media_type)
          when Block::Document, Block::Audio then media(blk.source, blk.media_type)
          when Block::ToolUse then { 'functionCall' => { 'name' => blk.name, 'args' => blk.input } }
          when Block::ToolResult
            name = names[blk.tool_use_id] || fallback_name || blk.tool_use_id
            { 'functionResponse' => { 'name' => name, 'response' => { 'result' => blk.text } } }
          end
        end

        # @api private
        def self.media(src, media_type)
          case src.kind
          when :base64 then { 'inlineData' => { 'mimeType' => media_type, 'data' => src.data } }
          else
            data = { 'fileUri' => src.kind == :url ? src.url : src.file_id }
            data['mimeType'] = media_type if media_type
            { 'fileData' => data }
          end
        end

        # Parses a +generateContent+ response body into an assistant {Message}.
        #
        # Thought parts become thinking blocks (with +thoughtSignature+ as the
        # signature). Function calls get our own ids; Gemini's id, when it
        # sends one, is kept as +provider_id+.
        #
        # @param body [Hash] the parsed response
        # @return [Message]
        def self.parse(body)
          candidate = body.dig('candidates', 0) || {}
          origin = { provider: PROVIDER, model: body['modelVersion'] }
          content = (candidate.dig('content', 'parts') || []).filter_map do |p|
            next unless p.is_a?(Hash)

            if (fc = p['functionCall'])
              Block::ToolUse.new(name: fc['name'], input: fc['args'] || {}, provider_id: fc['id'])
            elsif p['thought'] && p['text']
              Block::Thinking.new(text: p['text'], signature: p['thoughtSignature'], origin: origin)
            elsif p['text']
              Block::Text.new(text: p['text'])
            end
          end
          Message.new(role: :assistant, content: content,
                      meta: { finish_reason: candidate['finishReason'], usage: usage(body['usageMetadata']),
                              model: body['modelVersion'], provider: PROVIDER, raw: body }.compact)
        end

        # Maps +usageMetadata+ to {Usage}.
        #
        # +promptTokenCount+ includes cached content (inclusive accounting),
        # and tool-use prompt tokens are added to it. Gemini counts thoughts
        # apart from +candidatesTokenCount+; they are added back, so
        # +completion_tokens+ includes reasoning as it does elsewhere.
        #
        # @param raw [Hash, nil]
        # @return [Usage, nil]
        def self.usage(raw)
          return nil unless raw.is_a?(Hash) && !raw.empty?

          prompt = raw['promptTokenCount']
          output = raw.values_at('candidatesTokenCount', 'thoughtsTokenCount')
          thoughts = output.last
          Usage.new(prompt_tokens: prompt && (prompt + raw['toolUsePromptTokenCount'].to_i),
                    completion_tokens: (output.sum(&:to_i) if output.any?),
                    total_tokens: raw['totalTokenCount'], cache_read_tokens: raw['cachedContentTokenCount'],
                    reasoning_tokens: thoughts, accounting: :inclusive, source: :provider,
                    cost_status: CostStatus.unpriced(:not_reported))
        end

        # --- response objects ----------------------------------------------

        # A +generateContent+ response, in the +choices+ shape callers have
        # always read, plus provider-neutral readers.
        class Response
          attr_reader :raw_response

          def initialize(response)
            @raw_response = response
          end

          def choices
            [Choice.new(@raw_response['candidates']&.first)]
          end

          # @return [Array<Hash>] the first candidate's parts
          def parts
            @raw_response.dig('candidates', 0, 'content', 'parts') || []
          end

          def tool_use?
            parts.any? { |p| p.is_a?(Hash) && p['functionCall'] }
          end

          # @return [Usage, nil] the normalized usage
          def usage
            Gemini.usage(raw_usage)
          end

          # @return [Hash, nil] Gemini's own +usageMetadata+
          def raw_usage
            @raw_response['usageMetadata']
          end

          # The response as a provider-neutral assistant message. Function
          # calls get our own ids; Gemini's, when present, is +provider_id+.
          #
          # @return [Message]
          def to_message
            @to_message ||= Gemini.parse(@raw_response)
          end

          # Provider-neutral assistant text: all text parts joined.
          def text
            parts.filter_map { |p| p['text'] if p.is_a?(Hash) }.join
          end

          # Provider-neutral tool calls: +{ 'id', 'name', 'input' }+ with
          # +input+ parsed. Gemini gives no call id, so a stable one is made
          # from position and name, for tool_result correlation.
          def tool_calls
            parts.each_with_index.filter_map do |p, i|
              next unless p.is_a?(Hash) && (fc = p['functionCall'])

              { 'id' => "call_#{i}_#{fc['name']}", 'name' => fc['name'], 'input' => fc['args'] || {} }
            end
          end

          def to_s
            choices.map(&:to_s).join(' ')
          end
        end

        # The first candidate of a {Response}.
        class Choice
          attr_reader :message

          def initialize(candidate)
            @message = ResponseMessage.new(candidate&.dig('content', 'parts') || [])
          end

          def to_s
            @message.to_s
          end
        end

        # A candidate's text parts, joined.
        class ResponseMessage
          attr_reader :content

          def initialize(parts)
            parts = [parts] unless parts.is_a?(Array)
            @content = parts.filter_map { |p| p.is_a?(Hash) ? p['text'] : nil }.join
          end

          def to_s
            @content
          end
        end

        # One server-sent event of a streamed response.
        class StreamResponse
          attr_reader :choices

          def initialize(parsed)
            @choices = [StreamChoice.new(parsed)]
          end

          def to_s
            @choices.map(&:to_s).join
          end
        end

        # The choice of a {StreamResponse}.
        class StreamChoice
          attr_reader :delta

          def initialize(parsed)
            @delta = StreamDelta.new(parsed.dig('candidates', 0, 'content', 'parts', 0))
          end

          def to_s
            @delta.to_s
          end
        end

        # The first part of a streamed candidate.
        class StreamDelta
          attr_reader :content

          def initialize(part)
            @content = part&.dig('text') || ''
          end

          def to_s
            @content
          end
        end

        # An +embedContent+ response (one vector) or a +batchEmbedContents+
        # one (a vector per input, in input order).
        class EmbeddingResponse
          include EmbeddingResult

          attr_reader :embedding, :embeddings, :raw_response

          def initialize(data)
            @raw_response = data
            @embeddings = if data.key?('embeddings')
                            Array(data['embeddings']).map { |e| e['values'] }
                          else
                            [data.dig('embedding', 'values')].compact
                          end
            @embedding = @embeddings.first
          end
        end

        # @return [Hash{String => Class}]
        def self.legacy_classes
          { 'Response' => Response, 'Choice' => Choice, 'Message' => ResponseMessage,
            'StreamResponse' => StreamResponse, 'StreamChoice' => StreamChoice, 'StreamDelta' => StreamDelta,
            'EmbeddingResponse' => EmbeddingResponse }
        end

        private

        def embed_content(text) = { parts: [{ text: text.to_s }] }

        def embed_model(model) = model.to_s.delete_prefix('models/')

        def embed_fields(options)
          options.each_with_object({}) do |(key, value), out|
            field = EMBED_OPTIONS[key.to_sym]
            raise UnsupportedParameterError.new(key, provider: PROVIDER, operation: :embed) unless field

            out[field] = value unless value.nil?
          end
        end

        def symbolic(hash, key)
          return nil unless hash.is_a?(Hash)

          hash[key] || hash[key.to_s]
        end

        def content_to_parts(content)
          return [{ text: content.to_s }] unless content.is_a?(Array)

          parts = content.filter_map { |block| block_to_part(block) }
          parts.empty? ? [{ text: '' }] : parts
        end

        def block_to_part(block)
          return { text: block.to_s } unless block.is_a?(Hash)

          case symbolic(block, :type)
          when 'tool_use'
            { functionCall: { name: symbolic(block, :name), args: symbolic(block, :input) || {} } }
          when 'tool_result'
            { functionResponse: { name: symbolic(block, :name) || symbolic(block, :tool_use_id),
                                  response: { result: stringify(symbolic(block, :content)) } } }
          else
            { text: symbolic(block, :text) || '' }
          end
        end

        def text_of(content)
          return content.to_s unless content.is_a?(Array)

          content.map { |b| b.is_a?(Hash) ? (b['text'] || b[:text]) : b }.compact.join("\n")
        end

        def stringify(value)
          value.is_a?(String) ? value : JSON.generate(value)
        end

        def schema_empty?(schema)
          props = symbolic(schema, :properties)
          props.nil? || props.empty?
        end

        # Gemini rejects JSON Schema keys outside a small set.
        def sanitize_schema(schema)
          return schema unless schema.is_a?(Hash)

          out = schema.each_with_object({}) do |(k, v), kept|
            key = k.to_s
            next unless SCHEMA_KEYS.include?(key)

            kept[key] =
              case key
              when 'properties' then (v || {}).transform_values { |sub| sanitize_schema(sub) }
              when 'items' then sanitize_schema(v)
              else v
              end
          end
          nullable_type(out)
        end

        # Gemini takes one +type+ and a +nullable+ flag, not a type list:
        # +["string", "null"]+ becomes +"string"+, nullable.
        def nullable_type(schema)
          types = schema['type']
          return schema unless types.is_a?(Array)

          rest = types - ['null']
          out = schema.merge('type' => rest.size == 1 ? rest.first : rest)
          out['nullable'] = true if rest.size < types.size
          out
        end
      end
    end
  end
end
