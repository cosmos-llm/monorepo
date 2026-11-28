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
      #   +fileData+ (URL or uploaded file). In a tool result they follow
      #   the function responses as parts of their own, and the response's
      #   text notes it ({MEDIA_NOTE}): +functionResponse+ carries text only.
      #   A type Gemini does not read raises {UnsupportedAttachmentError}.
      # - Thought text is not sent back, but thought signatures are: a
      #   signed thinking block from the same model puts its +thoughtSignature+
      #   on the part that follows it, which is where Gemini put it (Gemini 3
      #   rejects a function call replayed without it).
      #
      # {CompletionRequest#reasoning} becomes +generationConfig.thinkingConfig+:
      # +thinkingLevel+ for an effort on Gemini 3, +thinkingBudget+ otherwise,
      # and +includeThoughts: true+ unless +display: :omitted+.
      #
      # Legacy hash messages are translated too: string content, and
      # Anthropic +tool_use+ / +tool_result+ blocks.
      # Tools become +functionDeclarations+ with the schema trimmed to the
      # keys Gemini accepts; sampling options (+stop+ as +stopSequences+) go
      # in +generationConfig+. A {ToolChoice} (or a +tool_choice+ it
      # reads) becomes +toolConfig.functionCallingConfig+. Any option not
      # lowered ({CHAT_OPTIONS}), such as a provider-shaped +tool_choice+,
      # raises {UnsupportedParameterError} rather than being dropped.
      #
      # A +response_format+ becomes +generationConfig.responseMimeType+
      # (+application/json+) plus, for +json_schema+, +responseSchema+, with
      # the schema trimmed as tool schemas are. Other types raise.
      class Gemini < Protocol
        PROVIDER = 'google'
        SCHEMA_KEYS = %w[type description properties required items enum format nullable].freeze

        def self.operations = %i[chat stream embed]
        def self.label = 'Gemini'

        # The media types Gemini reads: images, audio, video and PDF.
        MEDIA_TYPES = %w[
          image/png image/jpeg image/webp image/heic image/heif
          audio/wav audio/mpeg audio/aiff audio/aac audio/ogg audio/flac
          video/mp4 video/mpeg video/quicktime video/x-msvideo video/x-flv video/webm video/x-ms-wmv video/3gpp
          application/pdf
        ].freeze

        # Inline data, a URL or an uploaded file, for {MEDIA_TYPES}. A URL
        # with no known type is fetched by the client, since +fileData+
        # needs one. Text and other documents are converted.
        def self.media_support(blk)
          src = blk.source
          return :fetch if src.kind == :url && Attachment::Preparer.mime_type(blk).nil?

          media_from(blk, types: MEDIA_TYPES, sources: %i[base64 url file_id])
        end

        # The note a function response gets when its result's attachments
        # follow the responses as parts of their own.
        MEDIA_NOTE = '[attachment follows the function responses]'

        # The options a chat request lowers. Gemini's body is built field by
        # field, so any other option (+system+, +frequency_penalty+, a
        # +tool_choice+ {ToolChoice.recognize} cannot read, ...) would be
        # dropped: it raises instead.
        CHAT_OPTIONS = %w[model messages temperature max_tokens top_p top_k stop tools response_format].freeze

        def accepted_options(operation) = %i[chat stream].include?(operation) ? CHAT_OPTIONS : nil

        # Gemini's error statuses (+error.status+) and the class each one
        # means.
        ERROR_CLASSES = {
          'RESOURCE_EXHAUSTED' => RateLimitError, 'UNAUTHENTICATED' => AuthenticationError,
          'PERMISSION_DENIED' => AuthenticationError, 'NOT_FOUND' => ResourceNotFoundError,
          'UNAVAILABLE' => ServiceUnavailableError, 'INTERNAL' => ServerError
        }.freeze

        def error_classes = ERROR_CLASSES

        # --- instance seams ------------------------------------------------

        def accepts_response_format?(format) = %w[json_schema json_object].include?(format['type'])

        def lowers_reasoning? = true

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
          tool_config = tool_config(portable_tool_choice(request))
          body[:toolConfig] = tool_config if tool_config

          config = generation_config(request)
          body[:generationConfig] = config unless config.empty?
          body
        end

        def lowers_tool_choice? = true

        # Gemini's +functionCallingConfig.mode+ for each {ToolChoice#mode}.
        FUNCTION_CALLING_MODES = { auto: 'AUTO', none: 'NONE', required: 'ANY', tool: 'ANY' }.freeze

        # +toolConfig+ for a {ToolChoice}: the mode, and for a named tool
        # +allowedFunctionNames+. Gemini has no parallel-calls switch; the
        # chat's call cap stands in for it.
        #
        # @param choice [ToolChoice, nil]
        # @return [Hash, nil]
        def tool_config(choice)
          return nil unless choice

          config = { mode: FUNCTION_CALLING_MODES.fetch(choice.mode) }
          config[:allowedFunctionNames] = [choice.name] if choice.mode == :tool
          { functionCallingConfig: config }
        end

        # The request's +generationConfig+: sampling, output format and
        # thinking.
        #
        # @param request [CompletionRequest]
        # @return [Hash]
        def generation_config(request)
          { temperature: request.temperature, maxOutputTokens: request.max_tokens, topP: request.top_p,
            topK: request.extra['top_k'], stopSequences: request.stop && Array(request.stop) }
            .compact.merge(output_format(request))
            .merge(thinking_config(request.reasoning, request.model))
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

        # The +thinkingConfig+ for +reasoning+, or nothing for none.
        #
        # @param reasoning [Reasoning, nil]
        # @param model [String, nil]
        # @return [Hash]
        def thinking_config(reasoning, model)
          return {} unless reasoning&.on?

          config = if reasoning.type != :budget && model.to_s.match?(/gemini-(\d{2,}|[3-9])/)
                     { thinkingLevel: THINKING_LEVELS.fetch(reasoning.nearest_effort) }
                   else
                     { thinkingBudget: reasoning.budget_tokens }
                   end
          config[:includeThoughts] = true unless reasoning.display == :omitted
          { thinkingConfig: config }
        end

        # Gemini 3 +thinkingLevel+ for each effort.
        THINKING_LEVELS = { minimal: 'minimal', low: 'low', medium: 'medium', high: 'high', xhigh: 'high',
                            max: 'high' }.freeze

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
        # and a +functionCall+ arrives whole, as one tool-call fragment. A
        # signature on a part that is not a thought comes first, as a
        # thinking block of its own (indices 1, 2, ...), as {.parse} has it.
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
          return thought_chunks(part) if part['thought'] && part['text']

          out = []
          if (signature = part['thoughtSignature'])
            index = state[:signatures] = state.fetch(:signatures, 0) + 1
            out << StreamChunk.new(thinking: ThinkingDelta::Signature.new(index: index, signature: signature))
          end
          out << (part['functionCall'] ? call_chunk(part['functionCall'], state) : StreamChunk.text(part['text'].to_s))
          out.reject(&:empty?)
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
          wire = messages.each_with_object([]) do |msg, out|
            parts = parts_for(msg, names)
            next if parts.empty?

            if joins_responses?(out.last, msg)
              out.last['parts'].concat(parts)
            else
              out << { 'role' => msg.role == :assistant ? 'model' : 'user', 'parts' => parts }
            end
          end
          wire.each { |turn| responses_first!(turn) }
        end

        # Puts a turn's function responses before its other parts (the
        # media of tool results, a reminder), keeping each group's order.
        #
        # @api private
        def self.responses_first!(turn)
          parts = turn['parts']
          return unless parts.any? { |p| p.key?('functionResponse') }

          turn['parts'] = parts.partition { |p| p.key?('functionResponse') }.flatten
        end

        # @return [Boolean] whether +part+ carries media
        def self.media_part?(part) = part.key?('inlineData') || part.key?('fileData')

        # Whether +msg+ goes into +prev+, a user turn of function responses.
        # Parallel responses belong in one turn. A user message right after
        # them (a loop-guard reminder) joins that turn too, after the
        # responses, since Gemini wants turns to alternate.
        #
        # @api private
        def self.joins_responses?(prev, msg)
          return false unless prev && prev['role'] == 'user' && msg.role != :assistant

          responses = prev['parts'].reject { |p| media_part?(p) }.map { |p| p.key?('functionResponse') }
          return false unless responses.any?

          msg.tool_result? ? responses.all? : true
        end

        # The parts of one message. A signed thinking block is not a part of
        # its own: its signature goes on the next part (and is dropped when
        # nothing follows).
        #
        # @api private
        def self.parts_for(msg, names)
          signature = nil
          msg.content.each_with_object([]) do |blk, parts|
            next signature = blk.signature || signature if blk.is_a?(Block::Thinking)
            next unless (wire = part(blk, names, msg.name))

            wire['thoughtSignature'] = signature if signature
            signature = nil
            parts << wire
            parts.concat(result_media(blk)) if blk.is_a?(Block::ToolResult)
          end
        end

        # The images, documents and audio of a tool result, as parts that
        # follow the function responses: +functionResponse+ carries text
        # only.
        #
        # @api private
        def self.result_media(blk)
          blk.content.select { |b| Attachment::Preparer.media?(b) }.map { |b| media_part(b) }
        end

        # @api private
        def self.media_part(blk)
          if media_support(blk) == :unsupported
            unsupported_attachment!('Gemini', blk, "a #{Attachment::Preparer.mime_type(blk)} attachment")
          end

          media(blk.source, Attachment::Preparer.mime_type(blk))
        end

        # @api private
        def self.part(blk, names, fallback_name)
          case blk
          when Block::Text then blk.text.empty? ? nil : { 'text' => blk.text }
          when Block::Image, Block::Document, Block::Audio then media_part(blk)
          when Block::ToolUse then { 'functionCall' => { 'name' => blk.name, 'args' => Block.canonical(blk.input) } }
          when Block::ToolResult
            name = names[blk.tool_use_id] || fallback_name || blk.tool_use_id
            { 'functionResponse' => { 'name' => name, 'response' => { 'result' => result_text(blk) } } }
          end
        end

        # A result's text, with a note when it has attachments.
        #
        # @api private
        def self.result_text(blk)
          return blk.text if blk.content.none? { |b| Attachment::Preparer.media?(b) }

          [blk.text, MEDIA_NOTE].reject(&:empty?).join("\n")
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
        # signature). A signature on any other part (a function call, text)
        # becomes a thinking block with no text right before that part's
        # block, so it can be replayed in place. Empty text parts are left
        # out. Function calls get our own ids; Gemini's id, when it sends
        # one, is kept as +provider_id+.
        #
        # @param body [Hash] the parsed response
        # @return [Message]
        def self.parse(body)
          candidate = body.dig('candidates', 0) || {}
          origin = { provider: PROVIDER, model: body['modelVersion'] }
          content = (candidate.dig('content', 'parts') || []).grep(Hash).flat_map { |p| part_blocks(p, origin) }
          Message.new(role: :assistant, content: content,
                      meta: { finish_reason: candidate['finishReason'], usage: usage(body['usageMetadata']),
                              model: body['modelVersion'], provider: PROVIDER, raw: body }.compact)
        end

        # @api private
        def self.part_blocks(part, origin)
          signature = part['thoughtSignature']
          thought = ->(text) { Block::Thinking.new(text: text, signature: signature, origin: origin) }
          return [thought[part['text']]] if part['thought'] && part['text']

          [(thought[''] if signature), content_block(part)].compact
        end

        # @api private
        def self.content_block(part)
          if (fc = part['functionCall'])
            Block::ToolUse.new(name: fc['name'], input: fc['args'] || {}, provider_id: fc['id'])
          elsif part['text'].is_a?(String) && !part['text'].empty?
            Block::Text.new(text: part['text'])
          end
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

          # Provider-neutral assistant text: the text parts joined, thought
          # parts left out ({Message#thinking} has those).
          def text
            parts.filter_map { |p| p['text'] if p.is_a?(Hash) && !p['thought'] }.join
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

        # A candidate's text parts, joined; thought parts are left out.
        class ResponseMessage
          attr_reader :content

          def initialize(parts)
            parts = [parts] unless parts.is_a?(Array)
            @content = parts.filter_map { |p| p['text'] if p.is_a?(Hash) && !p['thought'] }.join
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

        # An OpenAI +image_url+ part: a +data:+ URL goes inline, any other
        # URL by reference.
        def legacy_image_url(block)
          ref = symbolic(block, :image_url)
          url = (ref.is_a?(Hash) ? symbolic(ref, :url) : ref).to_s
          attachment = Attachment.load(url)
          self.class.media_part(attachment.to_block)
        rescue AttachmentError => e
          raise UnsupportedAttachmentError.new(nil, provider: PROVIDER, reason: e.message)
        end

        def block_to_part(block)
          return { text: block.to_s } unless block.is_a?(Hash)

          case (type = symbolic(block, :type))
          when 'tool_use'
            { functionCall: { name: symbolic(block, :name), args: symbolic(block, :input) || {} } }
          when 'tool_result'
            { functionResponse: { name: symbolic(block, :name) || symbolic(block, :tool_use_id),
                                  response: { result: stringify(symbolic(block, :content)) } } }
          when 'image', 'document', 'audio' then self.class.media_part(Block.from_h(block))
          when 'image_url' then legacy_image_url(block)
          when 'thinking', 'redacted_thinking' then nil
          when 'text', nil then { text: symbolic(block, :text).to_s }
          else
            raise UnsupportedAttachmentError.new(nil, provider: PROVIDER,
                                                      reason: "Gemini cannot carry a #{type} content block")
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
