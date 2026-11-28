# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # Deadlines on a run; see {Loop}.
      module Loop
        # What a call answers when a run deadline cut it short, or passed
        # before it ran (the Rust +TIMED_OUT_TEXT+).
        TIMED_OUT = "Stopped: the run's time limit passed before this call finished. It may or may not have " \
                    'taken effect.'

        # How a {Run} keeps its {Deadlines} (+lib/TODO/-1121+): a
        # {DeadlineClock}, and the token every chat verb and tool call runs
        # under, which cancels itself when a limit passes. A deadline ends
        # the run as a cancel does, but with +:timed_out+: the text streamed
        # so far is kept (the best result so far, labelled as such), calls
        # left without a result get {TIMED_OUT}, a +deadline_reached+ event
        # and a user note say why, and +result[:deadline]+ is the
        # {DeadlineHit}. The limits span the whole run, retries included.
        class Run
          # The token the run's verbs and tools run under: the +cancel:+
          # token, or, with deadlines, a child of it that cancels itself
          # when a limit passes.
          #
          # @api private
          # @return [Cosmos::Llm::CancelToken, nil]
          attr_reader :token

          private

          def setup_deadlines(options)
            @token = @cancel
            @deadline = nil
            deadlines = Deadlines.coerce(options[:deadlines])
            return unless deadlines.set?

            @deadline_clock = DeadlineClock.new(deadlines, clock: options[:clock])
            @token = @deadline_clock.token(@cancel)
          end

          # Re-arms the per-step limit; the limit that has already passed,
          # if any.
          def step_expired
            return nil unless @deadline_clock

            @deadline_clock.start_step
            @deadline_clock.expired
          end

          # Runs a model call with the idle limit armed (when streaming)
          # and, on the real clock, a watchdog.
          def listening(&)
            return yield unless @deadline_clock

            @deadline_clock.listening! if @on_chunk
            watched(&)
          ensure
            @deadline_clock&.quiet!
          end

          # A watchdog wakes the run's waits when a limit passes; a fake
          # clock is only read at the checks.
          def watched(&)
            return yield unless @deadline_clock&.monotonic?

            DeadlineWatch.during(@deadline_clock, @token, &)
          end

          def heard = @deadline_clock&.heard!

          # The deadline that stopped the run, once its token noticed.
          def deadline_hit
            return nil unless @deadline_clock

            @token.cancelled?
            @deadline_clock.hit
          end

          # What a call cut short answers.
          def cut_short_text = @deadline_clock&.hit ? TIMED_OUT : INTERRUPTED

          # Ends the run on a deadline: the event, a note for the model,
          # then +turn_finished+ (Rust +StopReason::TimedOut+).
          def time_out(hit)
            @deadline = hit
            @log.deadline_reached(hit)
            @on_event&.call(:deadline_reached, hit)
            last = @chat.messages.last
            unless last&.role == :user && !last.tool_result?
              @chat.add_message(Cosmos::Llm::Message.user("[Run stopped: #{hit.describe}]"))
            end
            @log.turn_finished(@steps_taken, :timed_out)
            stop!(:timed_out)
            nil
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
