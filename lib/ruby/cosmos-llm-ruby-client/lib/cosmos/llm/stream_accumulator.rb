# frozen_string_literal: true

require 'json'
require 'cosmos/llm/errors'
require 'cosmos/llm/message'
require 'cosmos/llm/stream_chunk'

module Cosmos
  module Llm
    # The arguments of a streamed tool call are not valid JSON.
    class ToolCallParseError < InvalidResponseError; end

    # The arguments of a streamed tool call were cut off: the stream ended
    # early, or the model hit its output limit, before the JSON was complete.
    class ToolCallTruncatedError < ToolCallParseError; end

    # Rebuilds the assistant {Message} from a stream of {StreamChunk}s.
    #
    # Text, thinking and tool calls come out as blocks in the order the model
    # produced them, as the Rust +StreamAccumulator+ does. Tool-call argument
    # fragments are joined per index and parsed when the message is built
    # ({#to_message}); invalid JSON raises {ToolCallParseError}, or
    # {ToolCallTruncatedError} when the stream ended without a finish reason
    # or on the output limit.
    #
    # A stream that ends early still gives a message: what arrived, with
    # +finish_reason+ nil.
    #
    # @example
    #   acc = Cosmos::Llm::StreamAccumulator.new
    #   acc.push(Cosmos::Llm::StreamChunk.text('Hello, '))
    #   acc.push(Cosmos::Llm::StreamChunk.new(delta: 'world', finish_reason: 'stop'))
    #   acc.to_message.text # => "Hello, world"
    class StreamAccumulator
      # Finish reasons that mean the output limit was hit.
      MAX_TOKENS_REASONS = %w[length max_tokens MAX_TOKENS].freeze

      # @return [String] the text so far
      attr_reader :text

      # @return [String, nil] the finish reason, once reported
      attr_reader :finish_reason

      # @return [Usage, nil] the last usage reported
      attr_reader :usage

      def initialize
        @text = +''
        @finish_reason = nil
        @usage = nil
        @slots = []
        @calls = {}
      end

      # Folds one chunk in.
      #
      # @param chunk [StreamChunk]
      # @return [self]
      def push(chunk)
        push_thinking(chunk.thinking) if chunk.thinking
        push_text(chunk.delta) unless chunk.delta.empty?
        @finish_reason = chunk.finish_reason if chunk.finish_reason
        @usage = chunk.usage if chunk.usage
        chunk.tool_calls.each { |delta| push_tool_call(delta) }
        self
      end

      alias << push

      # @return [Boolean] whether the output limit or an early end cut the
      #   stream short
      def truncated? = @finish_reason.nil? || MAX_TOKENS_REASONS.include?(@finish_reason)

      # The blocks so far, in the order the model produced them.
      #
      # @param origin [Hash, nil] +{ provider:, model: }+ for thinking blocks
      # @return [Array<Block>]
      # @raise [ToolCallParseError] for tool arguments that are not JSON
      def blocks(origin: nil)
        @slots.map do |slot|
          case slot[:kind]
          when :text then Block::Text.new(text: slot[:text])
          when :thinking then Block::Thinking.new(text: slot[:text], signature: slot[:signature], origin: origin)
          when :redacted then Block::RedactedThinking.new(data: slot[:data], origin: origin)
          when :tool then tool_use(@calls.fetch(slot[:index]))
          end
        end
      end

      # The assistant message: blocks in order, and +meta+ with
      # +finish_reason+, +usage+, +model+ and +provider+, as a non-streamed
      # parse has them.
      #
      # @param provider [String, nil] recorded in +meta+ and on thinking blocks
      # @param model [String, nil]
      # @return [Message]
      # @raise [ToolCallParseError, ToolCallTruncatedError]
      def to_message(provider: nil, model: nil)
        origin = provider && { provider: provider, model: model }
        Message.new(role: :assistant, content: blocks(origin: origin),
                    meta: { finish_reason: @finish_reason, usage: @usage, model: model, provider: provider }.compact)
      end

      private

      def push_text(delta)
        @text << delta
        last = @slots.last
        if last && last[:kind] == :text
          last[:text] << delta
        else
          @slots << { kind: :text, text: String.new(delta) }
        end
      end

      def push_thinking(delta)
        slot = thinking_slot(delta.is_a?(ThinkingDelta::Redacted) ? :redacted : :thinking, delta.index)
        case delta
        when ThinkingDelta::Text then slot[:text] << delta.text.to_s
        when ThinkingDelta::Signature then (slot[:signature] ||= +'') << delta.signature.to_s
        else slot[:data] << delta.data.to_s
        end
      end

      def thinking_slot(kind, index)
        found = @slots.find { |s| s[:kind] == kind && s[:index] == index }
        return found if found

        @slots << { kind: kind, index: index, text: +'', data: +'', signature: nil }
        @slots.last
      end

      def push_tool_call(delta)
        call = (@calls[delta.index] ||= new_call(delta.index))
        call[:id] = delta.id if delta.id
        call[:name] = String.new(delta.name) if delta.name
        call[:arguments] << delta.arguments if delta.arguments
      end

      def new_call(index)
        @slots << { kind: :tool, index: index }
        { id: nil, name: +'', arguments: +'' }
      end

      def tool_use(call)
        Block::ToolUse.new(name: call[:name], input: arguments(call), provider_id: call[:id])
      end

      def arguments(call)
        json = call[:arguments]
        return {} if json.strip.empty?

        JSON.parse(json)
      rescue JSON::ParserError => e
        error = truncated? ? ToolCallTruncatedError : ToolCallParseError
        raise error, "arguments of tool call #{call[:name].inspect} are not valid JSON " \
                     "(finish_reason #{@finish_reason.inspect}): #{e.message}"
      end
    end
  end
end
