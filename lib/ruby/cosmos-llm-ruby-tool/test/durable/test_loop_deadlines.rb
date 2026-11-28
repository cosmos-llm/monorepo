# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # Run deadlines (lib/TODO/-1121) on Loop runs, ported from the Rust
      # agent tests. The scripted stream's pacing goes through the
      # transport's sleeper, which moves a fake clock, so nothing really
      # sleeps.
      class TestLoopDeadlines < Minitest::Test
        include Cosmos::Llm::TestHelper

        Chunk = Cosmos::Llm::StreamChunk

        def setup
          @time = FakeClock.new
          @gaps = []
          @saved_sleeper = Cosmos::Llm::Transport.custom_sleeper
          Cosmos::Llm::Transport.sleeper = ->(seconds) { @time.advance(@gaps.empty? ? seconds : @gaps.shift) }
          time = @time
          @echo = Definition.new(:echo) do
            parameter :value, type: :string, required: true
            execute { |params| "echoed:#{params[:value]}" }
          end
          @sleep = Definition.new(:sleep) do
            execute do |_params|
              time.advance(60)
              Cosmos::Llm::CancelToken.check!
              'slept'
            end
          end
        end

        def teardown
          Cosmos::Llm::Transport.sleeper = @saved_sleeper
        end

        def text_chunks(*texts, finish: 'stop', call: nil)
          last = Chunk.new(finish_reason: call ? 'tool_calls' : finish,
                           tool_calls: call ? [{ index: 0, id: call[0], name: call[1], arguments: call[2] }] : [])
          chunks(*texts.map { |t| Chunk.text(t) }, last)
        end

        def run_loop(deadlines, tools: [@echo], **)
          events = []
          result = Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: tools, user: 'hi', max_steps: 4,
                            stream: true, events: events, deadlines: deadlines, clock: @time, **)
          [result, events]
        end

        def test_idle_fires_on_a_stream_that_stalls_after_three_chunks
          # Three chunks 100 ms apart, then five silent seconds.
          stub_replies text_chunks('one ', 'two ', 'three'), interval: 0.1
          @gaps.push(0.1, 0.1, 0.1, 5.0)
          result, events = run_loop({ idle_ms: 1_000 })

          assert_equal [:timed_out, DeadlineHit.new(kind: :idle, limit_ms: 1_000)], [result[:reason], result[:deadline]]
          # The best so far, labelled honestly.
          assert_equal 'one two three', result[:text]
          assert_equal Completion.new(type: :no_signal, stop: :timed_out), result[:verdict].completion
          assert_includes result[:messages].last.text, 'Run stopped'
          assert_stopped(events, 'stop.timed_out')
        end

        def assert_stopped(events, code)
          assert_equal({ 'type' => 'timed_out' }, events.reverse.find { |e| e['stop'] }['stop'])
          # The deadline and the stop come before the verdict and the timeline.
          assert_equal(%w[deadline_reached turn_finished run_verdict timeline], events.last(4).map { |e| e['type'] })
          failure = Tool.classify_run(events)

          assert_equal [code, :limit_reached, false], [failure.code, failure.category, failure.retryable]
        end

        def test_idle_does_not_fire_on_a_slow_steady_stream
          # 20 chunks, 500 ms apart: ten seconds in all, never a quiet second.
          stub_replies text_chunks(*['x'] * 20), interval: 0.5
          result, = run_loop({ idle_ms: 1_000 })

          assert_equal [:finished, 'x' * 20, nil], [result[:reason], result[:text], result[:deadline]]
          assert_in_delta 10.5, @time.now
        end

        def test_the_total_deadline_cuts_a_slow_tool_and_closes_the_history
          stub_replies text_chunks('Sleeping.', call: ['s1', 'sleep', '{}']), text_chunks('never'), interval: 0.1
          result, events = run_loop({ total_ms: 3_000 }, tools: [@sleep])

          assert_equal [:timed_out, :total, 'Sleeping.'], [result[:reason], result[:deadline].kind, result[:text]]
          tool_result = result[:messages].find(&:tool_result?)

          assert_includes tool_result.text, Loop::TIMED_OUT
          assert_equal 1, scripted_replies.remaining
          assert_stopped(events, 'stop.timed_out')
        end

        def test_the_per_step_deadline_is_re_armed_each_turn
          # Each step takes 3 s: two chunks and the finish, 1 s apart.
          turns = -> { [text_chunks('a', 'b', call: ['e1', 'echo', '{"value":"v"}']), text_chunks('c', 'd')] }
          stub_replies(*turns.call, interval: 1)
          result, = run_loop({ per_step_ms: 3_500 })

          assert_equal :finished, result[:reason]
          clear_replies

          # A total of five seconds cuts the second step short.
          stub_replies(*turns.call, interval: 1)
          result, = run_loop({ per_step_ms: 3_500, total_ms: 5_000 })

          assert_equal [:timed_out, :total, 'c'], [result[:reason], result[:deadline].kind, result[:text]]
        end

        def test_a_deadline_during_an_approval_stops_the_run
          stub_replies text_chunks('ok', call: ['s1', 'sleep', '{}']), 'never'
          approver = lambda do |_request|
            @time.advance(10)
            :allow
          end
          result, = run_loop({ total_ms: 5_000 }, tools: [Definition.new(:sleep) { requires_approval true }],
                                                  approver: approver)

          assert_equal :timed_out, result[:reason]
          assert_includes result[:messages].find(&:tool_result?).text, Loop::TIMED_OUT
        end

        def test_a_timed_out_run_is_not_retried
          stub_replies text_chunks('one', 'two'), 'again', interval: 0.1
          @gaps.push(0.1, 9.0)
          result, events = run_loop({ idle_ms: 1_000 }, run_retry: true)

          assert_equal [:timed_out, 'one'], [result[:reason], result[:text]]
          assert(events.none? { |e| e['type'] == 'retry_decided' })
          assert_equal 1, scripted_replies.remaining
        end

        def test_an_expired_total_stops_before_the_next_request
          stub_replies tool_call(:echo, value: 'x'), 'never'
          time = @time
          slow = Definition.new(:echo) do
            parameter :value, type: :string, required: true
            execute do |_|
              time.advance(10)
              'done'
            end
          end
          result, = run_loop({ total_ms: 5_000 }, tools: [slow])

          assert_equal [:timed_out, 1], [result[:reason], scripted_replies.remaining]
          assert_equal 'done', result[:messages].find(&:tool_result?).text
        end
      end
    end
  end
end
