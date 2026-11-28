# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # tool_options: in Loop.run (concurrency, the call cap, the choice) and
      # the exclusive flag on definitions and class tools.
      class TestLoopConcurrency < Minitest::Test
        include Cosmos::Llm::TestHelper

        # A class tool that must run alone.
        class Migrate < Base
          description 'Migrates the database'
          exclusive

          def execute = 'migrated'
        end

        def setup
          @spans = Queue.new
          spans = @spans
          @nap = Definition.new(:nap) do
            description 'Naps'
            parameter :n, type: :integer, required: true
            execute do |params|
              start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              sleep 0.1
              spans << [:nap, start, Process.clock_gettime(Process::CLOCK_MONOTONIC)]
              "nap #{params[:n]}"
            end
          end
        end

        def teardown
          clear_replies
          Cosmos::Llm::Instrumentation.reset!
          super
        end

        def run_loop(*tools, **)
          Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: tools.empty? ? [@nap] : tools,
                   user: 'go', max_steps: 5, **)
        end

        def naps(count) = Array.new(count) { |i| tool_call(:nap, n: i + 1) }

        def tool_texts(result) = result[:messages].select(&:tool_result?).map(&:text)

        def test_three_sleeping_tools_finish_together_in_call_order
          stub_replies(reply(*naps(3)), 'done')

          result = nil
          elapsed = Cosmos::Llm::Instrumentation.timed do
            result = run_loop(tool_options: { concurrency: :threads })
          end.last

          assert_operator elapsed, :<, 200
          assert_equal ['nap 1', 'nap 2', 'nap 3'], tool_texts(result)
          assert_equal :finished, result[:reason]
        end

        def test_an_exclusive_tool_never_overlaps_another
          stub_replies(reply(tool_call(:nap, n: 1), tool_call(:migrate), tool_call(:nap, n: 2)), 'done')
          migrate_spans = []
          on_event = ->(kind, payload) { migrate_spans << Time.now if kind == :tool && payload[:name] == :migrate }

          result = run_loop(@nap, Migrate, tool_options: { concurrency: :threads }, on_event: on_event)

          assert_equal ['nap 1', 'migrated', 'nap 2'], tool_texts(result)
          naps = Array.new(@spans.size) { @spans.pop }
          refute(naps.combination(2).any? { |(_, a0, a1), (_, b0, b1)| a0 < b1 && b0 < a1 },
                 'the naps on either side of the exclusive call ran apart')
          assert_predicate Migrate.spec, :exclusive
          assert_equal true, Migrate.spec.to_h['exclusive']
        end

        def test_calls_over_the_cap_get_an_error_result
          events = []
          Cosmos::Llm.subscribe('tool_calls_capped') { |e| events << e }
          stub_replies(reply(*naps(3)), 'done')
          seen = []
          on_event = ->(kind, payload) { seen << payload if kind == :tool }

          result = run_loop(tool_options: { calls: 2 }, on_event: on_event)

          results = result[:messages].select(&:tool_result?).flat_map(&:tool_results)
          assert_equal [false, false, true], results.map(&:is_error)
          assert_match(/at most 2 tool calls/, results.last.text)
          assert_equal 2, @spans.size
          assert_equal([[3, 2, 1]], events.map { |e| [e[:requested], e[:allowed], e[:capped]] })
          assert_equal 3, seen.size
          assert_empty result[:loop_detections]
        end

        def test_one_call_per_turn_is_asked_for_and_a_forced_choice_holds_once
          script = stub_replies(tool_call(:nap, n: 1), 'done')

          run_loop(tool_options: { calls: :one, choice: :nap })

          first, second = script.requests.map(&:tool_choice)
          assert_equal Cosmos::Llm::ToolChoice.new(mode: :tool, name: 'nap', parallel: false), first
          assert_equal Cosmos::Llm::ToolChoice.new(mode: :auto, parallel: false), second
        end

        def test_approvals_are_asked_in_order_before_any_call_runs
          gated = Definition.new(:gated) do
            requires_approval
            execute { 'gated ran' }
          end
          asked = []
          approver = lambda do |request|
            asked << [request.tool.to_s, @spans.size]
            :allow
          end
          stub_replies(reply(tool_call(:nap, n: 1), tool_call(:gated), tool_call(:nap, n: 2)), 'done')

          result = run_loop(@nap, gated, approver: approver, tool_options: { concurrency: :threads })

          assert_equal [['gated', 0]], asked
          assert_equal ['nap 1', 'gated ran', 'nap 2'], tool_texts(result)
        end

        def test_a_tool_not_found_still_raises_from_a_worker
          stub_replies(reply(tool_call(:nap, n: 1), tool_call(:ghost)), 'done')

          assert_raises(ToolNotFoundError) { run_loop(tool_options: { concurrency: :threads }) }
        end

        def test_progress_reaches_the_sinks_from_worker_threads
          busy = Definition.new(:busy) do
            parameter :n, type: :integer, required: true
            execute do |params|
              Tool.progress("step #{params[:n]}")
              'ok'
            end
          end
          stub_replies(reply(tool_call(:busy, n: 1), tool_call(:busy, n: 2)), 'done')
          progress = []

          run_loop(busy, tool_options: { concurrency: :threads },
                         on_event: ->(kind, payload) { progress << payload[:message] if kind == :tool_progress })

          assert_equal ['step 1', 'step 2'], progress.sort
        end

        # A run whose +stop+ tool cancels the token while +nap+ runs beside
        # it, with an exclusive +migrate+ after them.
        def cancelled_run
          token = Cosmos::Llm::CancelToken.new
          stop = Definition.new(:stop) do
            execute do |_params|
              token.cancel('enough')
              Cosmos::Llm::CancelToken.check!
            end
          end
          stub_replies(reply(tool_call(:nap, n: 1), tool_call(:stop), tool_call(:migrate)), 'unused')
          run_loop(@nap, stop, Migrate, cancel: token, tool_options: { concurrency: :threads })
        end

        def test_a_cancel_while_the_pool_runs_interrupts_the_run
          result = cancelled_run
          clear_replies

          assert_equal :interrupted, result[:reason]
          assert_equal(['nap 1', Loop::INTERRUPTED, Loop::INTERRUPTED],
                       tool_texts(result).map { |t| t.include?(Loop::INTERRUPTED) ? Loop::INTERRUPTED : t })
        end

        def test_unknown_tool_options_raise
          assert_raises(ArgumentError) { run_loop(tool_options: { rounds: 3 }) }
        end

        def test_a_chat_runs_class_tools_exclusively_too
          stub_replies(reply(tool_call(:nap, n: 1), tool_call(:migrate)), 'done')
          chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test')
                            .with_tools(@nap, Migrate).with_tool_options(concurrency: :threads)

          chat.ask('go')

          assert_equal ['nap 1', 'migrated'], chat.messages.select(&:tool_result?).map(&:text)
          assert_predicate Migrate, :exclusive?
          refute_predicate @nap, :exclusive?
        end

        def test_the_exclusive_flag_round_trips_on_the_spec
          spec = Definition.new(:lock) { exclusive }.spec

          assert_equal spec, Spec.from_h(JSON.parse(JSON.generate(spec.to_h)))
          assert_predicate Definition.from_spec(spec), :exclusive?
          refute Definition.new(:plain).spec.to_h.key?('exclusive')
        end
      end
    end
  end
end
