# frozen_string_literal: true

require 'cosmos/llm/cancel_token'
require 'cosmos/llm/stream_accumulator'
require 'cosmos/llm/instrumentation'

module Cosmos
  module Llm
    # Stopping a {Chat} from another thread, leaving a history every
    # provider accepts. Mirrors Rust +090-loop-interrupts+.
    #
    # {#cancel} is thread-safe. Each verb ({ChatLoop#complete},
    # {ChatLoop#generate}, {ChatLoop#run_tools}, {ChatLoop#step}, and so
    # {ChatLoop#ask}) runs under its own {CancelToken}, checked before each
    # request and each attempt of it, at every stream event, during a retry
    # backoff, and before each tool. The verb then raises {CancelledError},
    # with the history left like this:
    #
    # | Cancelled while          | History afterwards                                |
    # |--------------------------|---------------------------------------------------|
    # | streaming a reply        | an assistant message with the text the caller saw |
    # |                          | (+meta[:finish_reason] == "cancelled"+, {Message#cancelled?}); |
    # |                          | half-streamed tool calls and thinking are dropped |
    # | waiting on a request     | nothing new (the reply never arrived)             |
    # | running tools            | finished calls keep their results; the others get |
    # |                          | an +is_error+ result ({CANCELLED_NOT_RUN}, or      |
    # |                          | {CANCELLED_RUNNING} for the one that was running) |
    #
    # Results written by a cancel carry +meta[:turn_end] == "cancelled"+,
    # so {ChatLoop#phase} reads +:cancelled+ and the chat asks nothing until
    # the next message. {History.validate!} passes, and the next
    # {ChatLoop#ask} continues the conversation. A +cancelled+ event
    # ({Instrumentation::CancelledEvent}) is sent.
    #
    # A tool can stop early by checking {CancelToken.check!} (it raises
    # {CancelledError}, which the chat treats as the cancel). A tool that
    # does not check runs to its end; the cancel is seen right after.
    #
    # @example
    #   worker = Thread.new { chat.ask('Write the report') { |c| print c.text } }
    #   chat.cancel # from the UI thread
    #   worker.join # raises Cosmos::Llm::CancelledError in the worker
    #   chat.messages.last.cancelled? # => true, the text streamed so far
    #   chat.ask('Shorter, please')   # the history is valid
    module ChatCancel
      # What a call that never started answers after a cancel.
      CANCELLED_NOT_RUN = 'Cancelled before running: the user stopped this turn.'
      # What the call that was running answers after a cancel.
      CANCELLED_RUNNING = 'Cancelled while running: the user stopped this turn.'
      # The {ChatInput::TURN_END} of results a cancel wrote.
      TURN_CANCELLED = 'cancelled'

      # Cancels the verb running on this chat, from any thread.
      #
      # @param reason [String, nil] the {CancelledError}'s message
      # @return [Boolean] whether a run was going and is now cancelled; a
      #   cancel while nothing runs does nothing (use {#with_cancel_token}
      #   for a token that outlives runs)
      def cancel(reason = nil)
        token = @cancel_lock.synchronize { @run_token }
        token ? token.cancel(reason) : false
      end

      # Runs every later verb under a child of +token+, so cancelling
      # +token+ (a caller's, or one shared by several chats) stops them.
      # A cancelled token stays cancelled: every verb raises at once.
      #
      # @param token [CancelToken, nil] nil removes it
      # @return [self]
      def with_cancel_token(token)
        @cancel_parent = token
        self
      end

      # @return [Boolean] whether a verb is running on this chat
      def running? = !@cancel_lock.synchronize { @run_token }.nil?

      private

      # Runs a verb under a fresh token, unless one already runs (a verb
      # called by another). A cancel closes the open calls and is raised.
      def cancellable(&)
        return yield if @run_token && CancelToken.current.equal?(@run_token)

        token = start_run
        CancelToken.with_current(token, &)
      rescue CancelledError
        settle_cancel if token
        raise
      ensure
        finish_run(token) if token
      end

      def start_run
        token = @cancel_parent ? @cancel_parent.child : CancelToken.new
        @cancel_lock.synchronize { @run_token = token }
      end

      def finish_run(token)
        @cancel_lock.synchronize { @run_token = nil }
        token.release
      end

      def settle_cancel
        Instrumentation.with_context(chat_id: id) do
          closed = close_cancelled_calls
          stage = @cancel_stage || :request
          kept = @cancel_kept || false
          @cancel_stage = @cancel_kept = @running_call = nil
          Instrumentation.emit('cancelled') do
            Instrumentation::CancelledEvent.new(stage: stage, kept_partial: kept, closed_calls: closed)
          end
        end
      end

      # Answers every open call of the last turn. Returns how many.
      def close_cancelled_calls
        calls = ChatInput::OpenTurn.of(messages)&.calls || []
        calls.each do |call|
          text = Array(@running_call).include?(call.id) ? CANCELLED_RUNNING : CANCELLED_NOT_RUN
          add_result(call, text, :cancelled, turn_end: TURN_CANCELLED)
        end
        calls.size
      end

      # The stream block {Chat#request_on} hands the client: it checks the
      # token before each chunk and keeps what the caller saw.
      def guarded_stream(block, seen)
        return nil unless block

        proc do |chunk|
          CancelToken.check!
          seen.push(chunk)
          block.call(chunk)
        end
      end

      # Keeps the text a cancelled stream showed as an assistant message,
      # without tool calls or thinking (whose signature would not verify).
      # Its usage, when the stream reported any, is counted unless the
      # whole reply's already was (+spent+).
      def keep_partial(seen, route, spent:)
        @cancel_stage ||= seen ? :stream : :request
        return unless seen

        partial = seen.to_message(provider: route.provider, model: route.model)
        spend(partial.meta[:usage]) unless spent
        kept = text_only(partial)
        return unless kept

        @cancel_kept = true
        @state = @state.with(messages: [*messages, kept])
      end

      # +partial+ with its text blocks only, marked cancelled; nil when it
      # has no text.
      def text_only(partial)
        text = partial.content.grep(Block::Text)
        return nil if text.map(&:text).join.strip.empty?

        partial.with(content: text, meta: partial.meta.merge(finish_reason: 'cancelled'))
      end
    end
  end
end
