# frozen_string_literal: true

module Cosmos
  module Llm
    module Wire
      # OpenAI chat completions: {Message} <-> wire JSON. Every
      # OpenAI-compatible provider speaks this.
      #
      # - A tool result becomes a +role: 'tool'+ message with +tool_call_id+.
      #   Tool messages take text only, so an image in a result is replaced by
      #   a note and follows in an extra +user+ message.
      # - An assistant turn's tool calls go in +tool_calls+, with
      #   +function.arguments+ as a JSON string; with no text, +content+ is
      #   +null+, as OpenAI returns it.
      # - Thinking is dropped: chat completions has nothing to replay it into.
      module ChatCompletions
        PROTOCOL = 'Chat completions'
        IMAGE_NOTE = '[image attached in the next message]'

        # Renders a conversation as chat-completions +messages+.
        #
        # @param messages [Array<Message, Hash>]
        # @param provider [String] the provider slug the request goes to
        # @param model [String, nil]
        # @return [Array<Hash>]
        def self.render(messages, provider: 'openai', model: nil)
          Wire.prepare(messages, provider: provider, model: model).flat_map { |msg| render_message(msg) }
        end

        # @return [Array<Hash>] one or more wire messages for +msg+
        def self.render_message(msg)
          if msg.tool_result?
            rest = msg.content.reject { |b| b.is_a?(Block::ToolResult) || Wire.thinking?(b) }
            return tool_messages(msg) + (rest.empty? ? [] : render_message(msg.with(role: :user, content: rest)))
          end

          blocks = msg.content.reject { |b| Wire.thinking?(b) }
          wire = { 'role' => msg.role.to_s, 'content' => content(blocks) }
          wire['name'] = msg.name if msg.name
          calls = msg.tool_calls
          unless calls.empty?
            wire['content'] = nil if ['', []].include?(wire['content'])
            wire['tool_calls'] = calls.map { |c| tool_call(c) }
          end
          [wire]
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
          when Block::Image then { 'type' => 'image_url', 'image_url' => { 'url' => image_url(blk.source) } }
          when Block::Document then file_part(blk)
          when Block::Audio then audio_part(blk)
          else Wire.unsupported!(PROTOCOL, "a #{blk.class.name.split('::').last} block here")
          end
        end

        # @api private
        def self.image_url(src)
          case src.kind
          when :base64 then Wire.data_url(src.media_type, src.data)
          when :url then src.url
          else Wire.unsupported!(PROTOCOL, 'an image by file id')
          end
        end

        # @api private
        def self.file_part(blk)
          src = blk.source
          case src.kind
          when :base64 then { 'type' => 'file', 'file' => { 'file_data' => Wire.data_url(blk.media_type, src.data) } }
          when :file_id then { 'type' => 'file', 'file' => { 'file_id' => src.file_id } }
          else Wire.unsupported!(PROTOCOL, 'a document by URL')
          end
        end

        # @api private
        def self.audio_part(blk)
          Wire.unsupported!(PROTOCOL, 'audio that is not inline base64') unless blk.source.kind == :base64

          format = blk.media_type.to_s.split('/').last.to_s.sub('mpeg', 'mp3')
          { 'type' => 'input_audio', 'input_audio' => { 'data' => blk.source.data, 'format' => format } }
        end

        # @api private
        def self.tool_call(call)
          { 'id' => call.id, 'type' => 'function',
            'function' => { 'name' => call.name, 'arguments' => JSON.generate(call.input) } }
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

          images = []
          out = results.map do |result|
            held = result.content.grep(Block::Image)
            images.concat(held.map { |img| part(img) })
            text = result.text
            text = [text, IMAGE_NOTE].reject(&:empty?).join("\n") unless held.empty?
            wire = { 'role' => 'tool', 'tool_call_id' => result.tool_use_id, 'content' => text }
            wire['name'] = msg.name if msg.name
            wire
          end
          return out if images.empty?

          out + [{ 'role' => 'user',
                   'content' => [{ 'type' => 'text', 'text' => 'Image from the tool result above:' }, *images] }]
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
          content = []
          reasoning = message['reasoning_content'] || message['reasoning']
          if reasoning.is_a?(String) && !reasoning.empty?
            content << Block::Thinking.new(text: reasoning, origin: { provider: provider, model: body['model'] })
          end
          text = message['content']
          content << Block::Text.new(text: text) if text.is_a?(String) && !text.empty?
          (message['tool_calls'] || []).each do |call|
            fn = call['function'] || {}
            content << Block::ToolUse.new(name: fn['name'], input: Wire.parse_arguments(fn['arguments']),
                                          provider_id: call['id'])
          end
          Message.new(role: :assistant, content: content,
                      meta: { finish_reason: choice['finish_reason'], usage: body['usage'], model: body['model'],
                              provider: provider, raw: body }.compact)
        end
      end
    end
  end
end
