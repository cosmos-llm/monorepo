# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # Why {SteerHandle#inject} could not deliver a message. Mirrors the
      # Rust +SteerRefused+ (+tests/golden/steer_refused.json+):
      #
      # - +:runtime_unsupported+: the backend keeps no input channel open
      #   during a turn;
      # - +:run_terminal+: the run is over;
      # - +:stdin_closed+: the backend's turn ended and its input was closed;
      #   the run is finishing;
      # - +:not_started+: the run has not started (or not reached its
      #   prompt) yet.
      STEER_REFUSALS = %i[runtime_unsupported run_terminal stdin_closed not_started].freeze

      # Raised by {SteerHandle#inject!}.
      class SteerRefused < StandardError
        # What each refusal says, as the Rust +Display+.
        MESSAGES = { runtime_unsupported: 'the backend takes no input during a turn', run_terminal: 'the run has ended',
                     stdin_closed: "the backend's input is closed", not_started: 'the run has not started' }.freeze

        # @return [Symbol] one of {STEER_REFUSALS}
        attr_reader :reason

        def initialize(reason)
          @reason = reason
          super(MESSAGES.fetch(reason))
        end
      end

      # Pushes user messages into a running backend turn (lib/TODO/-1131).
      # Mirrors the Rust +SteerHandle+.
      #
      # Our own loop takes queued input at its next safe point. A foreign
      # backend can do the same when it keeps an input channel open during
      # the turn, which its spec declares in {BackendSpec#steering}:
      #
      # - +stdin_jsonl+: stdin stays open, and the prompt and every later
      #   message go in as one stream-json user line each (Claude Code with
      #   +--input-format stream-json+, which the spec adds under the
      #   +steering+ condition). Stdin is closed once the backend reports the
      #   end of its turn (a +result+ frame), never on a +tool_use+ stop: the
      #   model is paused mid-tool and still reading.
      # - +rpc+: a request on the protocol channel, for ACP agents that offer
      #   one (+{"sessionId", "prompt": [text block]}+).
      #
      # Pass a handle as +steer:+ to {Runner.run} and keep it: {#inject} is
      # the one decision point, delivering or saying why not. Each message
      # that reaches the backend is followed by an +input_delivered+ event.
      # A handle can be used for one run after another; each run resets it.
      # Thread-safe.
      #
      # @example
      #   handle = Cosmos::Llm::Backend::SteerHandle.new
      #   handle.inject('also update the docs') # => :not_started
      class SteerHandle
        def initialize
          @lock = Mutex.new
          @state = :not_started
          @queue = nil
        end

        # Why a message would not be delivered now, or nil when it would.
        #
        # @return [Symbol, nil] one of {STEER_REFUSALS}
        def refusal = @lock.synchronize { classify }

        # Sends +message+ to the running turn.
        #
        # +:ok+ means it is on its way: the run hands it to the backend's
        # input and then sends +input_delivered+. A message accepted just as
        # the turn ends may not get there; only +input_delivered+ says it
        # did.
        #
        # @param message [String]
        # @return [Symbol] +:ok+, or one of {STEER_REFUSALS}
        def inject(message)
          @lock.synchronize do
            reason = classify
            next reason if reason

            @queue.push(message.to_s)
            :ok
          rescue ClosedQueueError
            :stdin_closed
          end
        end

        # Like {#inject}, raising when the message cannot be delivered.
        #
        # @return [nil]
        # @raise [SteerRefused]
        def inject!(message)
          reason = inject(message)
          raise SteerRefused, reason unless reason == :ok
        end

        # The run opened its input channel; messages arrive in {#take}.
        # @api private
        def open
          @lock.synchronize do
            @queue = Thread::Queue.new
            @state = :open
          end
        end

        # The messages injected since the last call.
        # @api private
        # @return [Array<String>]
        def take
          @lock.synchronize do
            out = []
            out << @queue.pop(true) while @state == :open && !@queue.empty?
            out
          end
        end

        # This run has no input channel.
        # @api private
        def unsupported = @lock.synchronize { @state = :unsupported }

        # The backend's turn ended and its input is closed.
        # @api private
        def close
          @lock.synchronize do
            next unless @state == :open

            @queue.close
            @state = :closed
          end
        end

        # The run is over.
        # @api private
        def finish
          @lock.synchronize do
            @queue&.close
            @state = :terminal unless @state == :unsupported
          end
        end

        private

        def classify
          case @state
          when :open then @queue.closed? ? :stdin_closed : nil
          when :closed then :stdin_closed
          when :unsupported then :runtime_unsupported
          when :terminal then :run_terminal
          else :not_started
          end
        end
      end
    end
  end
end
