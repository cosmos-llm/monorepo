# frozen_string_literal: true

require 'cosmos/llm/message'
require 'cosmos/llm/stream_chunk'

module Cosmos
  module Llm
    # Moves +<think>...</think>+ spans that open models (DeepSeek R1, Qwen,
    # ...) write into their text over to thinking, for chat-completions
    # endpoints that return reasoning inline.
    #
    # Turn it on per request with +split_think_tags: true+ ({Client#reply},
    # {Chat#with_thinking}). {.split_message} does a whole message;
    # {Splitter} does a stream, holding back a partial tag until the next
    # chunk says what it is, so a tag cut across chunks is still found. Both
    # give the same blocks for the same text. Whitespace right after a
    # closing tag is dropped.
    #
    # @example
    #   Cosmos::Llm::ThinkTags.split('<think>plan</think>\n\nHi') # => ["plan", "Hi"]
    module ThinkTags
      OPEN = '<think>'
      CLOSE = '</think>'

      module_function

      # @param text [String]
      # @return [Array(String, String)] the thinking and the remaining text
      def split(text)
        splitter = Splitter.new
        parts = splitter.feed(text.to_s) + splitter.flush
        thinking = parts.select { |kind, _| kind == :thinking }.map(&:last).join
        [thinking, parts.select { |kind, _| kind == :text }.map(&:last).join]
      end

      # An assistant message with the think spans of its text blocks moved
      # into a thinking block placed before that text. Other messages, and
      # text with no tag, come back as they are.
      #
      # @param message [Message]
      # @return [Message]
      def split_message(message)
        return message unless message.role == :assistant && message.content.any? { |b| tagged?(b) }

        meta = message.meta
        origin = meta[:provider] && { provider: meta[:provider], model: meta[:model] }
        message.with(content: message.content.flat_map { |block| split_block(block, origin) })
      end

      # @api private
      def tagged?(block) = block.is_a?(Block::Text) && block.text.include?(OPEN)

      # @api private
      def split_block(block, origin)
        return [block] unless tagged?(block)

        thinking, text = split(block.text)
        [(Block::Thinking.new(text: thinking, origin: origin) unless thinking.empty?),
         (Block::Text.new(text: text) unless text.empty?)].compact
      end

      # Splits streamed text. {#push} takes a {StreamChunk} and returns the
      # chunks to pass on: thinking as {ThinkingDelta::Text} (index 0), the
      # rest as text, with the chunk's other fields on the last one. Text
      # that may be the start of a tag is held until it is known; a chunk
      # with a finish reason releases it.
      class Splitter
        def initialize
          @buffer = +''
          @inside = false
          @strip = false
        end

        # @param chunk [StreamChunk]
        # @return [Array<StreamChunk>]
        def push(chunk)
          parts = feed(chunk.delta)
          parts += flush if chunk.finish_reason
          chunks(parts, chunk)
        end

        # @api private
        # @return [Array<Array(Symbol, String)>] +[:text | :thinking, fragment]+ pairs
        def feed(text)
          @buffer << text.to_s
          out = []
          while (at = @buffer.index(tag))
            take(out, at)
            @buffer = @buffer[tag.length..]
            @strip = @inside
            @inside = !@inside
          end
          take(out, @buffer.length - partial_tag(tag))
          out
        end

        # @api private
        # @return [Array<Array(Symbol, String)>] what is still held back
        def flush
          out = []
          emit(out, @buffer)
          @buffer = +''
          out
        end

        # @return [Array<StreamChunk>] the text still held back, as chunks,
        #   for a stream that ended without a finish reason
        def finish = flush.map { |kind, text| part_chunk(kind, text) }

        private

        # The tag that ends the current span.
        def tag = @inside ? CLOSE : OPEN

        # Emits the first +length+ characters of the buffer and drops them.
        def take(out, length)
          emit(out, @buffer[0, length])
          @buffer = @buffer[length..]
        end

        def emit(out, text)
          text = text.lstrip if @strip && !@inside
          @strip = false if @strip && !text.empty?
          out << [@inside ? :thinking : :text, text] unless text.empty?
        end

        # The length of the longest end of the buffer that begins +tag+.
        def partial_tag(tag)
          (1...tag.length).reverse_each.find { |n| @buffer.end_with?(tag[0, n]) } || 0
        end

        # The chunks for +parts+; the last one also carries the rest of
        # +chunk+ (finish reason, usage, tool calls, its own thinking).
        def chunks(parts, chunk)
          rest = chunk.with(delta: '')
          out = parts.map { |kind, text| part_chunk(kind, text) }
          last = out.pop
          out + merge(last, rest)
        end

        def merge(last, rest)
          return [rest] if last.nil?
          return [rest.with(delta: last.delta)] if last.thinking.nil?

          rest.thinking ? [last, rest] : [rest.with(thinking: last.thinking)]
        end

        def part_chunk(kind, text)
          return StreamChunk.text(text) if kind == :text

          StreamChunk.new(thinking: ThinkingDelta::Text.new(index: 0, text: text))
        end
      end
    end
  end
end
