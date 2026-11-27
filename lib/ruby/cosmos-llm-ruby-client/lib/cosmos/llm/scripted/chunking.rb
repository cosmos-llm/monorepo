# frozen_string_literal: true

require 'json'
require 'cosmos/llm/block'
require 'cosmos/llm/stream_chunk'

module Cosmos
  module Llm
    module Scripted
      # How a scripted reply is cut into stream chunks, as the Rust mock's
      # +Chunking+:
      #
      # - +:per_word+ (the default): each word with the whitespace before it;
      # - +:whole+: one fragment per block;
      # - +:per_character+: one character at a time, tool-call JSON included,
      #   which is the case that breaks a careless accumulator;
      # - an Integer +n+: at most +n+ characters (+0+ is +:whole+).
      #
      # Tool-call arguments are cut the same way as text.
      Chunking = Data.define(:mode) do
        def initialize(mode: :per_word)
          mode = mode.to_sym if mode.is_a?(String)
          unless Chunking::MODES.include?(mode) || (mode.is_a?(Integer) && !mode.negative?)
            raise ArgumentError, "chunking must be one of #{Chunking::MODES.join(', ')} or a character count, " \
                                 "got #{mode.inspect}"
          end

          super
        end

        # @param value [Chunking, Symbol, String, Integer, nil]
        # @return [Chunking]
        def self.coerce(value)
          case value
          when Chunking then value
          when nil then new
          else new(mode: value)
          end
        end

        # @return [String, Integer] the mode, as JSON holds it
        def to_h = mode.is_a?(Integer) ? mode : mode.to_s

        # Cuts +text+. The fragments always join back to +text+.
        #
        # @param text [String]
        # @return [Array<String>]
        def split(text)
          return [] if text.empty?

          case mode
          when :whole, 0 then [text]
          when :per_character then text.chars
          when :per_word then text.scan(/\s*\S+|\s+/)
          else text.chars.each_slice(mode).map(&:join)
          end
        end

        # The chunks a provider would stream for +message+, in block order:
        # text fragments, thinking deltas, tool calls (an opening delta with
        # id and name, then argument fragments), then a last chunk with the
        # finish reason and usage. A {StreamAccumulator} adds them up to
        # +message+ again, tool-use ids apart.
        #
        # @param message [Message]
        # @return [Array<StreamChunk>]
        def chunks_for(message)
          tools = -1
          out = message.content.each_with_index.flat_map do |block, position|
            tools += 1 if block.is_a?(Block::ToolUse)
            block_chunks(block, position, tools)
          end
          last = StreamChunk.new(finish_reason: message.meta[:finish_reason], usage: message.meta[:usage])
          last.empty? ? out : out << last
        end

        private

        def block_chunks(block, position, tool_index)
          case block
          when Block::Text then split(block.text).map { |t| StreamChunk.text(t) }
          when Block::Thinking then thinking_chunks(block, position)
          when Block::RedactedThinking
            [StreamChunk.new(thinking: ThinkingDelta::Redacted.new(index: position, data: block.data))]
          when Block::ToolUse then tool_chunks(block, tool_index)
          else []
          end
        end

        # An opening delta, even an empty one, fixes the block's place.
        def thinking_chunks(block, index)
          deltas = [ThinkingDelta::Text.new(index: index, text: '')]
          deltas.concat(split(block.text).map { |t| ThinkingDelta::Text.new(index: index, text: t) })
          deltas << ThinkingDelta::Signature.new(index: index, signature: block.signature) if block.signature
          deltas.map { |d| StreamChunk.new(thinking: d) }
        end

        def tool_chunks(block, index)
          opening = ToolCallDelta.new(index: index, id: block.provider_id || block.id, name: block.name)
          fragments = split(JSON.generate(block.input)).map { |a| ToolCallDelta.new(index: index, arguments: a) }
          [opening, *fragments].map { |d| StreamChunk.new(tool_calls: [d]) }
        end
      end

      # Chunking modes other than a character count.
      Chunking::MODES = %i[whole per_character per_word].freeze
    end
  end
end
