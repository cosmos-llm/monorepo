# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # Questions inside a Tool::Loop run (1134): settled from the answer
      # cache, the default or the timeout policy, or the run stops with
      # :awaiting_input, the Rust exec exit code 73 as a reason; and the
      # input_* events in the Rust AgentEvent shape.
      class TestLoopQuestions < Minitest::Test
        include Cosmos::Llm::TestHelper

        RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust-tool/tests/golden', __dir__)

        # Asks which palette to use, with the options given in its input.
        class Paint < Base
          description 'Paints with a palette'
          string :ask, required: false

          def execute(ask: nil)
            options = ask ? JSON.parse(ask).transform_keys(&:to_sym) : {}
            palette = Tool.ask('Which palette?', choices: %w[dusk neon], key: 'palette', **options)
            "painted #{palette.inspect}"
          end
        end

        # Counts its runs; never asks.
        class Count < Base
          description 'Counts'

          class << self
            attr_accessor :runs
          end

          def execute
            Count.runs += 1
            'counted'
          end
        end

        def setup = Count.runs = 0

        def teardown
          clear_replies
          super
        end

        def paint(options = {}) = tool_call(:paint, ask: JSON.generate(options))

        def run_loop(**)
          @events = []
          Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [Paint, Count], user: 'go',
                   events: @events, **).tap { |r| @result = r }
        end

        def input_events = @events.select { |e| e['type'].start_with?('input_') }

        # Each input event's type, and who answered when it was resolved.
        def input_kinds = input_events.map { |e| [e['type'], e.dig('response', 'responded_by')].compact }

        def painted = @result[:messages][2].text

        def test_an_unanswerable_question_stops_the_run_awaiting_input
          stub_replies(reply(paint, tool_call(:count)))
          run_loop

          call_id = @result[:messages][1].tool_calls.first.id

          assert_equal [:awaiting_input, 'Which palette?', call_id],
                       [@result[:reason], @result[:pending_input].prompt, @result[:pending_input].call_id]
          assert_equal [%w[input_requested]], input_kinds
          assert_equal [0, { 'error' => Loop::NOT_RUN_AWAITING }], [Count.runs, JSON.parse(@result[:messages][3].text)]
        end

        def test_the_stop_reads_as_interrupted_in_the_events_and_verdict
          stub_replies(paint)
          run_loop
          finished = @events.select { |e| e['type'] == 'turn_finished' }.last

          assert_equal({ 'type' => 'interrupted' }, finished['stop'])
          assert_equal({ 'type' => 'no_signal', 'stop' => { 'type' => 'interrupted' } },
                       @result[:verdict].completion.to_h)
          Cosmos::Llm::History.validate!(@result[:chat].messages)
        end

        def test_a_cached_answer_is_used_without_a_request_event
          cache = MemoryAnswerCache.new
          request = HumanInputRequest.choice('x', 'Which palette?', %w[dusk neon], key: 'palette', scope: :project)
          ids = HumanInput::ScopeIds.new(project: '/repo')
          cache.put(HumanInput::CacheKey.for_request(request, ids), 'neon')
          stub_replies(paint(scope: 'project'), 'done')
          run_loop(human_input: { cache: cache, project: '/repo' })

          assert_equal [:finished, 'painted "neon"'], [@result[:reason], painted]
          assert_equal [%w[input_resolved cache]], input_kinds
        end

        def test_a_changed_schema_misses_the_cache
          cache = MemoryAnswerCache.new
          request = HumanInputRequest.choice('x', 'Which palette?', %w[dusk], key: 'palette', scope: :project)
          cache.put(HumanInput::CacheKey.for_request(request, HumanInput::ScopeIds.new(project: '/repo')), 'dusk')
          stub_replies(paint(scope: 'project'))
          run_loop(human_input: { cache: cache, project: '/repo' })

          assert_equal :awaiting_input, @result[:reason]
        end

        def test_a_default_answers_the_question
          stub_replies(paint(default: 'dusk'), 'done')
          run_loop

          assert_equal 'painted "dusk"', painted
          assert_equal [%w[input_requested], %w[input_resolved default]], input_kinds
        end

        def test_a_timeout_applies_its_policy_at_once
          stub_replies(paint(timeout_ms: 5_000, on_timeout: 'skip'), 'done')
          run_loop

          assert_equal ['painted nil', 'timeout'], [painted, input_events.last.dig('response', 'responded_by')]
        end

        def test_an_abort_on_timeout_fails_the_question_and_the_call
          stub_replies(paint, 'done')
          run_loop(human_input: { timeout_ms: 5_000 })

          assert_equal :finished, @result[:reason]
          assert_equal({ 'type' => 'input_failed', 'request_id' => "#{@result[:messages][1].tool_calls.first.id}/1",
                         'error' => { 'type' => 'timed_out', 'after_ms' => 5_000 } }, input_events.last)
          assert_match(/no answer within 5000 ms/, painted)
        end

        def test_ask_user_stops_the_run_and_a_seeded_cache_answers_the_next
          ask = tool_call(:ask_user, prompt: 'Tabs or spaces?', options: %w[tabs spaces], key: 'indent',
                                     scope: 'project')
          stub_replies(ask)
          first = Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [Tool.ask_user_tool], user: 'go')
          pending = first[:pending_input]
          cache = MemoryAnswerCache.new
          cache.put(HumanInput::CacheKey.for_request(pending, HumanInput::ScopeIds.new(project: '/repo')), 'tabs')
          stub_replies(ask, 'ok')
          second = Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [Tool.ask_user_tool], user: 'go',
                            human_input: { cache: cache, project: '/repo' })

          assert_equal %i[awaiting_input finished], [first[:reason], second[:reason]]
          assert_equal({ 'values' => 'tabs', 'responded_by' => 'cache' }, JSON.parse(second[:messages][2].text))
        end

        def test_input_events_have_the_rust_shape
          stub_replies(paint(default: 'dusk'), 'done')
          run_loop
          golden = JSON.parse(File.read(File.join(RUST_GOLDEN, 'input_event.json'))).to_h { |e| [e['type'], e] }

          input_events.each do |event|
            assert_equal golden.fetch(event['type']).keys.sort, event.keys.sort
          end
          request = HumanInputRequest.from_h(input_events.first['request'])

          assert_equal [:choice, 'palette', 'dusk'], [request.kind, request.key, request.default]
        end

        def test_unknown_human_input_keys_are_rejected
          assert_raises(ArgumentError) { run_loop(human_input: { sure: true }) }
        end
      end
    end
  end
end
