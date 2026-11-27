# frozen_string_literal: true

module Cosmos
  module Llm
    module Wire
      # Anthropic Messages: {Message} <-> wire JSON.
      #
      # - System messages are hoisted into the top-level +system+ field.
      # - Tool-role messages become +user+ turns of +tool_result+ blocks, and
      #   consecutive results fold into one turn.
      # - Thinking is sent only with its signature, and only to the model that
      #   wrote it ({Wire.replayable?}).
      # - Cache hints become +cache_control+; a message's hint goes on its last
      #   block that can carry one.
      module Anthropic
        PROVIDER = 'anthropic'

        # Renders the request fields for a conversation.
        #
        # @param messages [Array<Message, Hash>]
        # @param model [String, nil] the model the request goes to
        # @param system [String, nil] an extra system prompt placed before any
        #   system messages (what +Client#with_system+ sets)
        # @return [Hash] +'messages'+, and +'system'+ when there is one
        def self.render(messages, model: nil, system: nil)
          msgs = Wire.prepare(messages, provider: PROVIDER, model: model)
          system_msgs, rest = msgs.partition { |m| m.role == :system }
          out = { 'messages' => render_messages(rest) }
          sys = render_system(system, system_msgs)
          out['system'] = sys if sys
          out
        end

        # @param messages [Array<Message>] no system messages
        # @return [Array<Hash>] wire messages
        def self.render_messages(messages)
          messages.each_with_object([]) do |msg, wire|
            if msg.role == :tool && msg.tool_results.empty?
              raise InvalidRequestError, 'Anthropic needs a tool_result block in a tool message; ' \
                                         'build it with Message.tool_result'
            end

            blocks = with_message_cache(msg.content.filter_map { |b| block(b) }, msg.cache)
            if msg.tool_result?
              # Parallel results arrive as one turn. Fold only into a turn
              # that is itself results: Anthropic wants them first.
              prev = wire.last
              if prev && prev['role'] == 'user' && prev['content'].is_a?(Array) &&
                 prev['content'].all? { |b| b['type'] == 'tool_result' }
                prev['content'].concat(blocks)
              else
                wire << { 'role' => 'user', 'content' => blocks }
              end
            elsif blocks.size == 1 && blocks[0]['type'] == 'text' && !blocks[0].key?('cache_control')
              wire << { 'role' => msg.role.to_s, 'content' => blocks[0]['text'] }
            else
              wire << { 'role' => msg.role.to_s, 'content' => blocks }
            end
          end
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
          when Block::Image then cached({ 'type' => 'image', 'source' => source(blk.source) }, blk.cache)
          when Block::Document
            cached({ 'type' => 'document', 'source' => source(blk.source, blk.media_type) }, blk.cache)
          when Block::Audio then Wire.unsupported!('Anthropic', 'audio')
          when Block::Thinking
            return nil unless blk.signature

            { 'type' => 'thinking', 'thinking' => blk.text, 'signature' => blk.signature }
          when Block::RedactedThinking then { 'type' => 'redacted_thinking', 'data' => blk.data }
          when Block::ToolUse then { 'type' => 'tool_use', 'id' => blk.id, 'name' => blk.name, 'input' => blk.input }
          when Block::ToolResult then tool_result(blk)
          end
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
                      meta: { finish_reason: body['stop_reason'], usage: body['usage'], model: body['model'],
                              provider: PROVIDER, raw: body }.compact)
        end
      end
    end
  end
end
