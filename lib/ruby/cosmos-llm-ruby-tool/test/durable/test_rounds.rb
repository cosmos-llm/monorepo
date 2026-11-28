# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module Tool
      # Rounds.run and BestSoFar (lib/TODO/-1121), ported from the Rust
      # run_rounds tests, on a fake clock.
      class TestRounds < Minitest::Test
        def setup
          @time = FakeClock.new
        end

        def rounds(max, deadlines: nil, cancel: nil, &)
          Rounds.run(max_rounds: max, deadlines: deadlines, cancel: cancel, clock: @time, &)
        end

        def test_every_round_runs_without_limits
          out = rounds(3) { |n, _| RoundResult.scored(n.to_f, "draft #{n}") }

          assert_equal [:completed, 3, 'draft 3'], [out.status, out.rounds, out.best.value]
        end

        def test_a_critique_that_hits_total_after_round_two_returns_round_two
          scores = [0.4, 0.9, 0.95]
          out = rounds(3, deadlines: { total_ms: 2_500 }) do |n, _|
            # Round 3 would be the best, but takes too long.
            @time.advance(n == 3 ? 10 : 1)
            RoundResult.scored(scores[n - 1], "round #{n}")
          end

          assert_equal [:timed_out, 2], [out.status, out.rounds]
          assert_equal [2, 'round 2'], [out.best.round, out.best.value]
          assert_equal :total, out.deadline.kind
        end

        def test_per_step_is_re_armed_each_round
          out = rounds(4, deadlines: { per_step_ms: 1_500 }) do |n, _|
            @time.advance(1)
            RoundResult.scored(1.0, n)
          end

          assert_equal [:completed, 4], [out.status, out.rounds]
          # Ties keep the first.
          assert_equal 1, out.best.value
        end

        def test_cancelling_returns_the_best_so_far_as_interrupted
          cancel = Cosmos::Llm::CancelToken.new
          out = rounds(5, cancel: cancel) do |n, _|
            @time.advance(1)
            2.times { cancel.cancel } if n == 2 # idempotent
            RoundResult.scored(n.to_f, n)
          end

          assert_equal [:interrupted, 1, nil], [out.status, out.best.value, out.deadline]
        end

        def test_a_round_cut_short_by_the_deadline_token_does_not_count
          out = rounds(3, deadlines: { total_ms: 1_500 }) do |n, _|
            @time.advance(1)
            Cosmos::Llm::CancelToken.check!
            RoundResult.scored(n.to_f, n)
          end

          assert_equal [:timed_out, 1, 1], [out.status, out.rounds, out.best.value]
        end

        def test_a_round_can_end_the_run_early
          out = rounds(9) do |n, _|
            r = RoundResult.scored(0.5, n)
            n == 2 ? r.and_stop : r
          end

          assert_equal [:completed, 2], [out.status, out.rounds]
        end

        def test_a_round_sees_the_best_so_far
          seen = []
          rounds(3) do |n, best|
            seen << best&.round
            RoundResult.scored(n.to_f, n)
          end

          assert_equal [nil, 1, 2], seen
        end

        def test_best_so_far_keeps_the_highest_the_earlier_on_a_tie
          best = BestSoFar.new

          assert best.offer(Candidate.new(round: 1, score: 0.5, value: 'a'))
          assert_nil best.offer(Candidate.new(round: 2, score: 0.5, value: 'b'))
          assert best.offer(Candidate.new(round: 3, score: 0.6, value: 'c'))
          assert_equal 'c', best.best.value
        end

        def test_round_trips_the_rust_rounds_outcome_golden
          hash = RustCrate.json(:tool, 'tests/golden/rounds_outcome.json')

          assert_equal hash, RoundsOutcome.from_h(hash).to_h
        end
      end
    end
  end
end
