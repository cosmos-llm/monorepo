# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module Tool
      # Deadlines, DeadlineClock and DeadlineWatch (lib/TODO/-1121),
      # ported from the Rust deadline tests. Nothing really sleeps.
      class TestDeadlines < Minitest::Test
        def setup
          @time = FakeClock.new
        end

        def clock(**limits) = DeadlineClock.new(Deadlines.new(**limits), clock: @time)

        def test_builders_and_the_golden
          d = Deadlines.new.total(600).idle(60)

          assert_equal [600_000, nil, 60_000], [d.total_ms, d.per_step_ms, d.idle_ms]
          refute_predicate Deadlines.new, :set?
          hash = RustCrate.json(:tool, 'tests/golden/deadlines.json')

          assert_equal hash, Deadlines.from_h(hash).to_h
        end

        def test_remaining_is_the_sooner_of_total_and_per_step
          assert_nil clock(idle_ms: 1_000).remaining
          c = clock(total_ms: 100_000, per_step_ms: 30_000)
          @time.advance(10)

          assert_equal [20.0, :per_step], c.remaining
          @time.advance(70)
          c.start_step

          assert_equal [20.0, :total], c.remaining
          @time.advance(30)

          assert_equal [0.0, :total], c.remaining
          assert_equal 'per_step_ms', DeadlineHit.new(kind: :per_step, limit_ms: 1).field
        end

        def test_the_clock_picks_the_earliest_limit
          c = clock(total_ms: 10_000, per_step_ms: 3_000, idle_ms: 1_000)
          @time.advance(3)

          assert_equal :per_step, c.expired.kind
        end

        def test_idle_counts_only_while_listening_and_resets_on_each_chunk
          c = clock(idle_ms: 1_000)
          @time.advance(5)

          assert_nil c.expired
          c.listening!
          4.times do
            @time.advance(0.9)
            c.heard!
          end

          assert_nil c.expired
          @time.advance(1.0)

          assert_equal DeadlineHit.new(kind: :idle, limit_ms: 1_000), c.expired
        end

        def test_the_first_hit_is_kept
          c = clock(per_step_ms: 1_000, total_ms: 5_000)
          @time.advance(2)

          assert_equal :per_step, c.expired.kind
          @time.advance(10)
          c.start_step

          assert_equal :per_step, c.expired.kind
        end

        def test_the_token_cancels_itself_with_the_hit
          c = clock(total_ms: 1_000)
          parent = Cosmos::Llm::CancelToken.new
          token = c.token(parent)
          child = token.child

          refute_predicate child, :cancelled?
          @time.advance(1)

          assert_raises(Cosmos::Llm::CancelledError) { child.check! }
          assert_equal "the run's time limit (1000 ms) passed", token.reason
          refute_predicate parent, :cancelled?
        end

        def test_the_watch_cancels_the_token_once_a_limit_is_due
          c = clock(total_ms: 1_000)
          @time.advance(2)
          token = c.token
          DeadlineWatch.new(c, token).stop

          assert_predicate token, :cancelled?
          assert_equal :total, c.hit.kind
        end

        def test_hit_descriptions
          assert_equal 'the limit on silence from the model (60000 ms) passed',
                       DeadlineHit.new(kind: :idle, limit_ms: 60_000).describe
        end

        def test_reads_the_rust_deadline_event
          event = RustCrate.json(:tool, 'tests/golden/integrity_event.json').find do |e|
            e['type'] == 'deadline_reached'
          end

          assert_equal event['hit'], DeadlineHit.from_h(event['hit']).to_h
        end
      end
    end
  end
end
