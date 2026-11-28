# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # A scored result from one round: the round (from 1), its score
      # (higher is better) and the value. Mirrors the Rust +Candidate+.
      Candidate = Data.define(:round, :score, :value) do
        # @param hash [Hash] the serde shape
        # @return [Candidate]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_sym)
          new(round: h[:round], score: h[:score], value: h[:value])
        end

        # @return [Hash] the Rust serde shape
        def to_h = { 'round' => round, 'score' => score, 'value' => value }
      end

      # Keeps the best candidate offered so far; on a tie, the earlier one.
      class BestSoFar
        # @return [Candidate, nil]
        attr_reader :best

        def initialize
          @best = nil
        end

        # Offers a candidate.
        #
        # @param candidate [Candidate]
        # @return [Candidate, nil] the candidate when it is now the best
        def offer(candidate)
          return nil if @best && candidate.score <= @best.score

          @best = candidate
        end
      end

      # What a round returns: a scored value (or none), and whether the
      # run should stop after it (the result converged).
      RoundResult = Data.define(:score, :value, :done) do
        def initialize(score: nil, value: nil, done: false)
          super
        end

        # @return [RoundResult] a scored result; carry on
        def self.scored(score, value) = new(score: score, value: value)

        # @return [RoundResult] a round that produced nothing
        def self.none = new

        # @return [RoundResult] marked as the last round
        def and_stop = with(done: true)

        # @return [Boolean] whether the round produced a candidate
        def candidate? = !score.nil?
      end

      # How a run of rounds ended, one per run, the first cause winning:
      # +completed+, +timed_out+ (+deadline+ says which) or +interrupted+;
      # +best+ is the best candidate from the rounds that finished, never
      # a round cut short. Mirrors the Rust +RoundsOutcome+.
      ROUNDS_STATUSES = %i[completed timed_out interrupted].freeze

      # @see ROUNDS_STATUSES
      RoundsOutcome = Data.define(:status, :best, :rounds, :deadline) do
        def initialize(status:, rounds:, best: nil, deadline: nil)
          status = status.to_sym
          raise ArgumentError, "unknown rounds status #{status.inspect}" unless ROUNDS_STATUSES.include?(status)

          super(status: status, best: best && (best.is_a?(Candidate) ? best : Candidate.from_h(best)),
                rounds: rounds.to_i, deadline: deadline && DeadlineHit.from_h(deadline))
        end

        # @param hash [Hash] the serde shape
        # @return [RoundsOutcome]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_sym)
          new(**h.slice(*members))
        end

        # @return [Hash] the Rust serde shape
        def to_h
          h = { 'status' => status.to_s }
          h['best'] = best.to_h if best
          h['rounds'] = rounds
          h['deadline'] = deadline.to_h if deadline
          h
        end
      end

      # Runs a candidate producer (best-of-n, refine, critique) round by
      # round against {Deadlines} and a cancel token, and returns the best
      # candidate so far instead of raising. The Ruby +run_rounds+ of Rust
      # (+lib/TODO/-1121+).
      #
      # +total+ bounds the whole run and +per_step+ each round; +idle+ does
      # not apply. Each round runs under the deadline token
      # ({Cosmos::Llm::CancelToken.current}), so a model call inside it
      # stops when a limit passes. A round that a limit or the token cut
      # short, by raising +Cosmos::Llm::CancelledError+ or by returning
      # after the limit, does not count.
      #
      # @example
      #   out = Cosmos::Llm::Tool::Rounds.run(deadlines: { total_ms: 60_000 }, max_rounds: 3) do |n, best|
      #     draft = revise(best&.value)
      #     Cosmos::Llm::Tool::RoundResult.scored(judge(draft), draft)
      #   end
      #   out.status # => :completed, :timed_out or :interrupted
      #   out.best.value
      module Rounds
        # @param deadlines [Deadlines, Hash, nil]
        # @param cancel [Cosmos::Llm::CancelToken, nil]
        # @param max_rounds [Integer]
        # @param clock [#call, nil] monotonic seconds (a test's fake clock)
        # @yield [n, best] round +n+ (from 1) and the best so far
        # @yieldreturn [RoundResult]
        # @return [RoundsOutcome]
        def self.run(max_rounds:, deadlines: nil, cancel: nil, clock: nil, &round)
          clock = DeadlineClock.new(deadlines, clock: clock)
          Runner.new(clock, clock.token(cancel), cancel).run(max_rounds, &round)
        end

        # One run of rounds.
        # @api private
        class Runner
          def initialize(clock, token, cancel)
            @clock = clock
            @token = token
            @cancel = cancel
            @best = BestSoFar.new
            @rounds = 0
          end

          def run(max_rounds, &round)
            (1..max_rounds).each do |n|
              stop = stopped
              return stop if stop

              @clock.start_step
              result = attempt(n, &round)
              return result if result.is_a?(RoundsOutcome)

              @rounds = n
              @best.offer(Candidate.new(round: n, score: result.score, value: result.value)) if result.candidate?
              break if result.done
            end
            finish(:completed)
          end

          private

          # The round's result, or the outcome when it was cut short.
          def attempt(number, &round)
            result = Cosmos::Llm::CancelToken.with_current(@token) { round.call(number, @best.best) }
            stopped || result
          rescue Cosmos::Llm::CancelledError
            stopped || raise
          end

          # The outcome when the run must stop now: a deadline already
          # seen, the caller's cancel, then a deadline passing now.
          def stopped
            hit = @clock.hit
            return finish(:timed_out, hit) if hit
            return finish(:interrupted) if @cancel&.cancelled?

            hit = @clock.expired
            hit ? finish(:timed_out, hit) : nil
          end

          def finish(status, hit = nil)
            RoundsOutcome.new(status: status, best: @best.best, rounds: @rounds, deadline: hit)
          end
        end
        private_constant :Runner
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
