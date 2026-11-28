# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # Time limits on a run, in milliseconds, each optional: +total_ms+
      # for the whole run, +per_step_ms+ re-armed when each model turn
      # starts, and +idle_ms+, silence from the model, reset by every
      # streamed chunk. +idle+ bounds quiet periods, not runtime: a slow,
      # steady stream never trips it. It is separate from the transport's
      # read timeout, which is per request. The Ruby half of the Rust
      # +cosmos_llm_tool::deadline+ (+lib/TODO/-1121+); round-trips its
      # +deadlines+ golden.
      #
      # +Loop.run(deadlines:)+ enforces them through a
      # +Cosmos::Llm::CancelToken+ that cancels itself when a limit passes
      # ({DeadlineClock#token}): the transport checks it at every stream
      # event and before each attempt, the run before each turn and each
      # tool call, and a tool can check it too. A deadline stops the run as
      # a cancel does, keeping what streamed, and the run returns with
      # +:timed_out+ and the {DeadlineHit}. {Rounds.run} races
      # round-by-round candidate producers against the same limits.
      #
      # @example
      #   Cosmos::Llm::Tool::Loop.run(client: client, tools: tools, user: msg,
      #                               deadlines: { total_ms: 300_000, idle_ms: 60_000 })
      Deadlines = Data.define(:total_ms, :per_step_ms, :idle_ms) do
        def initialize(total_ms: nil, per_step_ms: nil, idle_ms: nil)
          super(total_ms: total_ms&.to_i, per_step_ms: per_step_ms&.to_i, idle_ms: idle_ms&.to_i)
        end

        # @param value [Deadlines, Hash, nil]
        # @return [Deadlines]
        def self.coerce(value)
          case value
          when Deadlines then value
          when nil then new
          else from_h(value)
          end
        end

        # @param hash [Hash] the serde shape, string or symbol keys
        # @return [Deadlines]
        def self.from_h(hash)
          new(**hash.transform_keys(&:to_sym).slice(*members))
        end

        # @param seconds [Numeric]
        # @return [Deadlines] with the total limit
        def total(seconds) = with(total_ms: (seconds * 1000).round)

        # @param seconds [Numeric]
        # @return [Deadlines] with the per-step limit
        def per_step(seconds) = with(per_step_ms: (seconds * 1000).round)

        # @param seconds [Numeric]
        # @return [Deadlines] with the idle limit
        def idle(seconds) = with(idle_ms: (seconds * 1000).round)

        # @return [Boolean] whether any limit is set
        def set? = !(total_ms || per_step_ms || idle_ms).nil?

        # @return [Hash] the Rust serde shape, unset limits left out
        def to_h = super.transform_keys(&:to_s).compact

        def to_json(*args) = to_h.to_json(*args)
      end

      # Which limit passed, as the Rust +DeadlineKind+ names them.
      DEADLINE_KINDS = %i[total per_step idle].freeze

      # A deadline that passed: which one and its limit. Mirrors the Rust
      # +DeadlineHit+.
      DeadlineHit = Data.define(:kind, :limit_ms) do
        def initialize(kind:, limit_ms:)
          kind = kind.to_sym
          raise ArgumentError, "unknown deadline kind #{kind.inspect}" unless DEADLINE_KINDS.include?(kind)

          super(kind: kind, limit_ms: limit_ms.to_i)
        end

        # @param hash [Hash, DeadlineHit]
        # @return [DeadlineHit]
        def self.from_h(hash)
          return hash if hash.is_a?(DeadlineHit)

          new(**hash.transform_keys(&:to_sym).slice(*members))
        end

        # @return [String] the {Deadlines} field that sets it, for a
        #   message that says which setting to raise
        def field = "#{kind}_ms"

        # @return [String] one line for a person or the model
        def describe
          what = { total: "the run's time limit", per_step: "the step's time limit",
                   idle: 'the limit on silence from the model' }.fetch(kind)
          "#{what} (#{limit_ms} ms) passed"
        end

        # @return [Hash] the Rust serde shape
        def to_h = { 'kind' => kind.to_s, 'limit_ms' => limit_ms }

        def to_json(*args) = to_h.to_json(*args)
      end

      # The clock-holding half of {Deadlines} for one run. Thread-safe.
      #
      # The clock is any callable that returns monotonic seconds; tests pass
      # a fake one, so nothing ever really sleeps. +idle+ counts only while
      # the run listens to the model ({#listening!} to {#quiet!}), from the
      # last chunk heard ({#heard!}).
      class DeadlineClock
        # The monotonic clock.
        MONOTONIC = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }

        # @return [Deadlines]
        attr_reader :deadlines

        # @param deadlines [Deadlines, Hash]
        # @param clock [#call, nil] returns seconds; defaults to {MONOTONIC}
        def initialize(deadlines, clock: nil)
          @deadlines = Deadlines.coerce(deadlines)
          @clock = clock || MONOTONIC
          @lock = Mutex.new
          @run_start = @step_start = now
          @heard = nil
          @hit = nil
        end

        # @return [Boolean] whether the clock is the real one
        def monotonic? = @clock.equal?(MONOTONIC)

        # @return [Float] the clock's seconds now
        def now = @clock.call.to_f

        # Re-arms the per-step limit.
        #
        # @return [void]
        def start_step = @lock.synchronize { @step_start = now }

        # Starts counting silence from now: a model call began.
        #
        # @return [void]
        def listening! = @lock.synchronize { @heard = now }

        # The model sent something: silence counts from now.
        #
        # @return [void]
        def heard! = listening!

        # The model call ended: silence no longer counts.
        #
        # @return [void]
        def quiet! = @lock.synchronize { @heard = nil }

        # @return [DeadlineHit, nil] the first limit that passed, once one has
        def hit = @lock.synchronize { @hit }

        # The limit that has passed, if any; the first one found is kept as
        # {#hit}.
        #
        # @return [DeadlineHit, nil]
        def expired
          @lock.synchronize do
            at, hit = earliest
            @hit ||= hit if at && at <= now
            @hit
          end
        end

        # Seconds left before the sooner of the total and per-step limits,
        # and which one (idle not counted); 0 once passed; nil with neither
        # set. For bounding a wait the run does not stream through.
        #
        # @return [Array(Float, Symbol), nil]
        def remaining
          @lock.synchronize do
            at, hit = earliest(idle: false)
            at && [[at - now, 0.0].max, hit.kind]
          end
        end

        # Seconds until the earliest limit, idle included; nil with none
        # armed. What a watchdog waits.
        #
        # @return [Float, nil]
        def next_in
          @lock.synchronize do
            at, = earliest
            at && [at - now, 0.0].max
          end
        end

        # A token that cancels itself once a limit passes, with the hit's
        # description as its reason; a child of +parent+ (the caller's
        # cancel), so cancelling that still works.
        #
        # @param parent [Cosmos::Llm::CancelToken, nil]
        # @return [Cosmos::Llm::CancelToken]
        def token(parent = nil)
          Cosmos::Llm::CancelToken.new(parent: parent, poll: -> { expired&.describe })
        end

        private

        # +[time, DeadlineHit]+ of the earliest armed limit.
        def earliest(idle: true)
          d = @deadlines
          candidates = [[@run_start, :total, d.total_ms], [@step_start, :per_step, d.per_step_ms]]
          candidates << [@heard, :idle, d.idle_ms] if idle && @heard
          at, kind, limit = candidates.select { |_, _, l| l }.map { |from, k, l| [from + (l / 1000.0), k, l] }
                                      .min_by(&:first)
          at && [at, DeadlineHit.new(kind: kind, limit_ms: limit)]
        end
      end

      # Wakes up when a {DeadlineClock}'s next limit is due and checks its
      # token, which then cancels itself: so a run waiting on the token (a
      # tool's +CancelToken.pause+, a retry backoff) stops on time instead
      # of at its next check. A socket read that delivers nothing is not
      # interrupted: the transport's read timeout bounds that.
      class DeadlineWatch
        # The longest nap between checks, in seconds.
        NAP = 1.0

        # @param clock [DeadlineClock]
        # @param token [Cosmos::Llm::CancelToken] from {DeadlineClock#token}
        def initialize(clock, token)
          @clock = clock
          @token = token
          @lock = Mutex.new
          @cond = ConditionVariable.new
          @stopped = false
          @thread = Thread.new { watch }
        end

        # Watches while the block runs.
        #
        # @return [Object] the block's value
        def self.during(clock, token)
          watch = new(clock, token)
          yield
        ensure
          watch&.stop
        end

        # Stops watching.
        #
        # @return [void]
        def stop
          @lock.synchronize do
            @stopped = true
            @cond.broadcast
          end
          @thread.join
        end

        private

        def watch
          @lock.synchronize do
            @cond.wait(@lock, (@clock.next_in || NAP).clamp(0.001, NAP)) until @stopped || @token.cancelled?
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
