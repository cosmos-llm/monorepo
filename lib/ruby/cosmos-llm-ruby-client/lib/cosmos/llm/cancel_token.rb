# frozen_string_literal: true

require 'cosmos/llm/errors'

module Cosmos
  module Llm
    # A thread-safe "stop" flag, after Rust's +CancellationToken+ (Rust
    # +040-client-cancellation+): any thread may {#cancel} it, and the work
    # it was handed to checks it ({#check!}) or waits on it ({#wait}).
    #
    # Children ({#child}) are cancelled with their parent, so a caller's
    # token can stop every run it is passed to. A token stays cancelled.
    #
    # A token can also cancel itself: +poll:+ is asked, whenever the token
    # (or a child of it) is checked, for a reason to cancel, such as a
    # deadline that has passed ({Cosmos::Llm::Tool::Deadlines} builds one).
    # Polling happens at the checks, so a wait ({#wait}) on a polled token
    # notices only once something cancels it or checks it again.
    #
    # The token a piece of work runs under is fiber-local
    # ({.with_current}, {.current}): the transport checks it before each
    # attempt and at each stream event, and waits on it instead of sleeping
    # through a retry backoff; a tool can check it too ({.check!}).
    #
    # @example
    #   token = Cosmos::Llm::CancelToken.new
    #   Thread.new { sleep 1; token.cancel }
    #   Cosmos::Llm::CancelToken.with_current(token) { client.stream(params) { |c| print c.text } }
    #   # => raises Cosmos::Llm::CancelledError once the token is cancelled
    class CancelToken
      KEY = :cosmos_llm_cancel_token
      private_constant :KEY

      class << self
        # @return [CancelToken, nil] the token the current fiber's work runs under
        def current = Thread.current[KEY]

        # Runs the block with +token+ as {.current}.
        #
        # @param token [CancelToken, nil]
        # @return [Object] the block's value
        def with_current(token)
          previous = Thread.current[KEY]
          Thread.current[KEY] = token
          yield
        ensure
          Thread.current[KEY] = previous
        end

        # Raises {CancelledError} when the current token is cancelled.
        #
        # @return [nil]
        def check! = current&.check!

        # Waits +seconds+, or less when the current token is cancelled
        # meanwhile, then raises if it was.
        #
        # @param seconds [Numeric]
        # @param sleeper [#call, nil] waits instead of the token (a test's
        #   no-op sleeper); the token is checked before and after
        # @return [nil]
        def pause(seconds, sleeper: nil)
          token = current
          token&.check!
          token && sleeper.nil? ? token.wait(seconds) : (sleeper || ->(s) { Kernel.sleep(s) }).call(seconds)
          token&.check!
        end
      end

      # @return [String, nil] what {#cancel} was given
      attr_reader :reason

      # @param parent [CancelToken, nil] cancels this one too
      # @param poll [#call, nil] returns a reason (a String) when the token
      #   should cancel itself, nil otherwise; asked at every check
      def initialize(parent: nil, poll: nil)
        @lock = Mutex.new
        @cond = ConditionVariable.new
        @cancelled = false
        @reason = nil
        @children = []
        @parent = parent
        @poll = poll
        @polls = !poll.nil? || parent&.polls? || false
        parent&.adopt(self)
      end

      # Cancels the token and its children. Safe from any thread.
      #
      # @param reason [String, nil]
      # @return [Boolean] whether this call cancelled it (false when it
      #   already was)
      def cancel(reason = nil)
        children = @lock.synchronize do
          return false if @cancelled

          @cancelled = true
          @reason = reason
          @cond.broadcast
          @children.dup
        end
        children.each { |child| child.cancel(reason) }
        true
      end

      # Whether the token is cancelled. A token with a +poll:+ (or a parent
      # with one) asks it first, and cancels itself when it gives a reason.
      #
      # @return [Boolean]
      def cancelled?
        return true if @lock.synchronize { @cancelled }
        return false unless @polls

        reason = @poll&.call
        if reason
          cancel(reason)
        else
          @parent&.cancelled?
        end
        @lock.synchronize { @cancelled }
      end

      # @return [nil]
      # @raise [CancelledError] when cancelled
      def check!
        raise CancelledError, @reason || 'cancelled' if cancelled?

        nil
      end

      # Waits up to +seconds+ for a cancel.
      #
      # @param seconds [Numeric, nil] nil waits until cancelled
      # @return [Boolean] whether the token is cancelled
      def wait(seconds = nil)
        return true if @polls && cancelled?

        wait_for(seconds && (monotonic + seconds))
      end

      # @return [CancelToken] a token cancelled with this one; {#release}
      #   it when done, so a long-lived parent does not keep it
      def child = CancelToken.new(parent: self)

      # Detaches a child from its parent.
      #
      # @return [self]
      def release
        @parent&.disown(self)
        self
      end

      # @api private
      # @return [Boolean] whether this token, or a parent, has a +poll:+
      def polls? = @polls

      # @api private
      def adopt(child)
        cancelled = @lock.synchronize do
          @children << child unless @cancelled
          @cancelled
        end
        child.cancel(@reason) if cancelled
      end

      # @api private
      def disown(child) = @lock.synchronize { @children.delete(child) }

      private

      def wait_for(deadline)
        @lock.synchronize do
          until @cancelled
            left = deadline && (deadline - monotonic)
            break if left && left <= 0

            @cond.wait(@lock, left)
          end
          @cancelled
        end
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
