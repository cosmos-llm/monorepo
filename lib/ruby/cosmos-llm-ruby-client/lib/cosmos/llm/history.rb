# frozen_string_literal: true

require 'cosmos/llm/errors'
require 'cosmos/llm/message'

module Cosmos
  module Llm
    # Why a history cannot be sent, or a message cannot be a truncation
    # point. +kind+ is +:dangling_tool_use+, +:orphan_tool_result+ or
    # +:not_user_message+, as in Rust's +HistoryError+ (+thread.rs+).
    class HistoryError < LocalError
      # @return [Symbol]
      attr_reader :kind

      # @return [Integer, nil] the offending message
      attr_reader :index

      # @return [String, nil] the tool call id
      attr_reader :id

      # @param kind [Symbol]
      # @param message [String]
      # @param index [Integer, nil]
      # @param id [String, nil]
      def initialize(kind, message = kind.to_s, index: nil, id: nil)
        @kind = kind
        @index = index
        @id = id
        super(message)
      end
    end

    # Checks on a conversation history, ported from the Rust tool crate's
    # +validate_history+.
    module History
      # Checks the invariants every provider relies on:
      #
      # 1. Every assistant tool call is answered by a result with the same id
      #    before any message that is not a result.
      # 2. Every result answers a call of the assistant message before it.
      #
      # Consecutive user messages are not checked: provider lowering merges
      # them where it must.
      #
      # @param messages [Array<Message>]
      # @return [void]
      # @raise [HistoryError] for the first violation
      # @example
      #   call = Cosmos::Llm::Message.assistant([Cosmos::Llm::Block::ToolUse.new(id: 'c1', name: 'echo', input: {})])
      #   Cosmos::Llm::History.validate!([Cosmos::Llm::Message.user('hi'), call]) # raises HistoryError
      def self.validate!(messages)
        open = []
        messages.each_with_index { |msg, index| open = step(open, msg, index) }
        dangling!(*open.first) unless open.empty?
      end

      # @return [Boolean] whether {.validate!} passes
      def self.valid?(messages)
        validate!(messages)
        true
      rescue HistoryError
        false
      end

      # The calls still open after +msg+, as +[index, id]+ pairs.
      #
      # @api private
      def self.step(open, msg, index)
        results = msg.tool_results.map(&:tool_use_id)
        return answer(open, results, index) unless results.empty?

        dangling!(*open.first) unless open.empty?
        msg.role == :assistant ? msg.tool_calls.map { |c| [index, c.id] } : []
      end

      # @api private
      def self.answer(open, results, index)
        results.reduce(open) do |still_open, id|
          pair = still_open.find { |_, open_id| open_id == id }
          orphan!(index, id) unless pair
          still_open - [pair]
        end
      end

      # @api private
      def self.dangling!(index, id)
        raise HistoryError.new(:dangling_tool_use, "message #{index}: tool call #{id} has no result",
                               index: index, id: id)
      end

      # @api private
      def self.orphan!(index, id)
        raise HistoryError.new(:orphan_tool_result, "message #{index}: tool result #{id} answers no call",
                               index: index, id: id)
      end
      private_class_method :step, :answer, :dangling!, :orphan!
    end
  end
end
