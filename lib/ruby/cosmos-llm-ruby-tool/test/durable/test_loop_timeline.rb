# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # Loop.run feeds a RunTimeline from its own events and seals it as
      # the run ends (lib/TODO/-1124).
      class TestLoopTimeline < Minitest::Test
        include Cosmos::Llm::TestHelper

        # A clock a test moves by hand.
        class Clock
          attr_accessor :now

          def initialize = @now = 0

          def call = @now

          def advance(millis) = @now += millis * 1000
        end

        def setup
          @clock = Clock.new
          @events = []
        end

        def client = Cosmos::Llm.new(:openai, model: 'gpt-4o', max_retries: 0)

        def recorder = RunTimeline::Recorder.new(clock: @clock)

        # A tool that takes +millis+ of the fake clock.
        def slow(name, millis, approval: false)
          clock = @clock
          Definition.new(name) do
            requires_approval if approval
            parameter :path, type: :string, required: true
            execute do |_params|
              clock.advance(millis)
              'ok'
            end
          end
        end

        def run_loop(tools, **)
          Loop.run(client: client, tools: tools, user: 'look', events: @events, timeline: recorder, **)
        end

        def test_the_result_carries_the_sealed_timeline_and_the_log_ends_with_it
          stub_replies reply(tool_call(:read, path: 'a')), 'Done.'
          result = run_loop([slow(:read, 300)])

          t = result[:timeline]
          assert_instance_of RunTimeline, t
          assert t.mark(:run_end)
          assert_equal 300_000, t.tool_occupancy.duration_us
          assert_equal :tool_execution, t.bottleneck.name
          assert_equal :finalize, t.last_phase
          assert_equal 'timeline', @events.last['type']
          assert_equal t.to_h, @events.last['timeline']
          assert_equal(1, @events.count { |e| e['type'] == 'timeline' })
        end

        def test_each_call_logs_its_finish_as_it_ends
          stub_replies reply(tool_call(:read, path: 'a'), tool_call(:read, path: 'b')), 'Done.'
          run_loop([slow(:read, 100)])

          types = @events.map { |e| e['type'] }
          assert_equal %w[tool_call_started tool_call_started tool_call_ready tool_call_ready
                          tool_started tool_finished tool_started tool_finished],
                       types.grep(/\Atool_/)
          t = RunTimeline.from_h(@events.last['timeline'])
          assert_equal([[0, 100_000], [100_000, 200_000]],
                       t.tools.map { |i| [i.start_us, i.end_us] })
        end

        def test_an_approval_wait_is_its_own_phase
          clock = @clock
          approver = lambda do |_request|
            clock.advance(2000)
            Decision.allow
          end
          stub_replies reply(tool_call(:write, path: 'a')), 'Done.'
          result = run_loop([slow(:write, 500, approval: true)], approver: approver)

          t = result[:timeline]
          types = @events.map { |e| e['type'] }
          assert_operator types.index('approval_requested'), :<, types.index('approval_resolved')
          assert_operator types.index('approval_resolved'), :<, types.index('tool_started')
          requested = @events.find { |e| e['type'] == 'approval_requested' }
          assert_equal 'write', requested['request']['tool']
          assert_equal({ 'type' => 'allow' }, @events.find { |e| e['type'] == 'approval_resolved' }['decision'])
          assert_equal :approval_wait, t.bottleneck.name
          assert_equal 2_000_000, t.approval_occupancy.duration_us
          assert_equal 500_000, t.tool_occupancy.duration_us
        end

        def test_a_streamed_turn_stamps_the_first_visible_output_at_its_text
          stub_replies reply(thinking('Let me think.'), 'Hello there')
          result = run_loop([], stream: true)
          t = result[:timeline]
          assert t.mark(:first_visible_output)
          assert_equal t.mark(:first_token), t.mark(:first_visible_output)
        end

        def test_a_failed_run_seals_after_the_error
          stub_replies error(TimeoutError, 'request timed out')
          assert_raises(TimeoutError) { run_loop([]) }

          assert_equal(%w[error timeline], @events.last(2).map { |e| e['type'] })
          t = RunTimeline.from_h(@events.last['timeline'])
          assert t.mark(:run_end)
          assert_equal :finalize, t.last_phase
        end

        def test_attempts_of_a_retried_run_share_one_timeline
          stub_replies error(TimeoutError, 'request timed out'), 'Done.'
          retrier = RunRetry.new(RunRetryPolicy.new, sleeper: ->(_s) {}, random: -> { 0.0 })
          result = run_loop([], run_retry: retrier)

          assert_equal(2, @events.count { |e| e['type'] == 'turn_started' })
          assert_equal(1, @events.count { |e| e['type'] == 'timeline' })
          t = result[:timeline]
          assert t.mark(:first_visible_output)
          assert_operator t.mark(:finalize_start), :>=, t.mark(:first_visible_output)
        end

        def test_the_timeline_goes_out_on_the_instrumentation_bus
          bus = Cosmos::Llm::Instrumentation::Bus.new
          Cosmos::Llm.instrumenter = bus
          seen = []
          bus.subscribe('timeline') { |e| seen << e }
          stub_replies 'Done.'
          result = run_loop([])
          assert_equal([result[:timeline]], seen.map { |e| e[:timeline] })
        ensure
          Cosmos::Llm::Instrumentation.reset!
        end

        def test_verbs_seal_the_timeline_when_the_run_is_done
          stub_replies 'Done.'
          run = Loop.start(client: client, tools: [], user: 'hi', timeline: recorder)
          refute run.timeline.mark(:run_end)
          run.generate
          assert run.done?
          assert run.timeline.mark(:run_end)
        end
      end
    end
  end
end
