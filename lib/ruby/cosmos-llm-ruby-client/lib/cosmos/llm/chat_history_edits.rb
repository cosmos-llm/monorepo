# frozen_string_literal: true

require 'cosmos/llm/history'

module Cosmos
  module Llm
    # Edits to a {Chat}'s history from outside a turn: appending, answering
    # a call the chat did not run, and cutting the history back. Included
    # into {Chat}; it reads +messages+ and replaces +@state+.
    module ChatHistoryEdits
      # Appends a message to the history.
      #
      # @param message [Message, Hash]
      # @return [self]
      def add_message(message)
        @state = @state.with(messages: [*messages, Message.coerce(message)])
        self
      end

      # Answers a tool call the chat did not run itself.
      #
      # @param tool_use_id [String] the id of the {Block::ToolUse}
      # @param content [String, Array<Block>]
      # @param is_error [Boolean]
      # @return [self]
      def add_tool_result(tool_use_id, content, is_error: false)
        add_message(Message.tool_result(tool_use_id, content, is_error: is_error))
      end

      # Drops the user message at +index+ and everything after it, returning
      # that message so it can be edited and sent again. {#usage} keeps what
      # was spent.
      #
      # @param index [Integer]
      # @return [Message]
      # @raise [HistoryError] when +index+ is not a plain user message
      def truncate_to(index)
        msg = index >= 0 ? messages[index] : nil
        unless msg && msg.role == :user && !msg.tool_result?
          raise HistoryError.new(:not_user_message, "message #{index} is not a user message", index: index)
        end

        @state = @state.with(messages: messages.take(index))
        msg
      end

      # Keeps the first +size+ messages and drops the rest, wherever the cut
      # falls (Rust's +history.truncate+), so a failed attempt can be undone
      # before it is run again. {#usage} keeps what was spent.
      #
      # @param size [Integer]
      # @return [Array<Message>] the messages dropped
      # @raise [HistoryError] when the cut would leave a tool call without
      #   its result
      def rewind_to(size)
        kept = messages.take([size, 0].max).tap { |k| History.validate!(k) }
        messages.drop(kept.size).tap { @state = @state.with(messages: kept) }
      end
    end
  end
end
