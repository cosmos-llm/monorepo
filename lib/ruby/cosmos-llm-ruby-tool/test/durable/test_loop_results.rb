# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # What the loop does with tool results: outcomes, multimodal content,
      # error results, class tools and progress.
      class TestLoopResults < Minitest::Test
        include Cosmos::Llm::TestHelper

        PNG = "\x89PNG\r\n".b

        # A class tool that reports progress and returns text plus an image.
        class ChartTool < Base
          description 'Draws a chart'
          string :title, required: true

          def execute(title:, tool_call: nil)
            progress "drawing #{title}", value: 1, total: 2
            ["#{title} (call #{tool_call.id})", Tool.image(PNG, media_type: 'image/png')]
          end
        end

        def client = Cosmos::Llm.new(:openai, model: 'gpt-4o')

        def run_loop(tools, **, &)
          Loop.run(client: client, tools: tools, user: 'go', max_steps: 4, **, &)
        end

        def last_result(script) = script.requests.last.messages.last

        def test_a_class_tool_runs_in_the_loop_with_a_multimodal_result
          script = stub_replies tool_call(:chart, { title: 'Sales' }), 'done'
          result = run_loop([ChartTool])

          assert_equal 'done', result[:text]
          message = last_result(script)
          blocks = message.tool_results.first.content
          assert_equal [Block::Text, Block::Image], blocks.map(&:class)
          assert_equal "Sales (call #{script.requests[1].messages[1].tool_calls.first.id})", blocks.first.text
          assert Cosmos::Llm::History.valid?(script.requests.last.messages)
        end

        def test_the_image_reaches_each_protocol_inside_the_result
          script = stub_replies tool_call(:chart, { title: 'Sales' }), 'done'
          run_loop([ChartTool])
          history = script.requests.last.messages

          anthropic = Cosmos::Llm::Protocols::AnthropicMessages.render_messages(history)
          content = anthropic.last['content'].first['content']
          assert_equal(%w[text image], content.map { |b| b['type'] })

          wire = Cosmos::Llm::Protocols::ChatCompletions.render(history)
          assert_equal(%w[user assistant tool user], wire.map { |m| m['role'] })
          assert_equal 'image_url', wire.last['content'][1]['type']
        end

        def test_progress_is_reported_as_an_event_and_an_agent_event
          stub_replies tool_call(:chart, { title: 'Sales' }), 'done'
          seen = []
          events = []
          on_event = ->(kind, payload) { seen << payload if kind == :tool_progress }
          run_loop([ChartTool], events: events, on_event: on_event)

          assert_equal 1, seen.size
          assert_equal({ name: 'chart', message: 'drawing Sales', value: 1, total: 2 }, seen.first.except(:call_id))
          delta = events.find { |e| e['type'] == 'tool_output_delta' }
          assert_equal({ 'type' => 'tool_output_delta', 'call_id' => seen.first[:call_id], 'chunk' => 'drawing Sales' },
                       delta)
          finished = events.find { |e| e['type'] == 'tool_finished' }
          assert_equal(%w[text image], finished['result']['content'].map { |b| b['type'] })
          assert_equal false, finished['result']['is_error']
        end

        def test_bad_arguments_go_back_to_the_model_as_an_error_result
          script = stub_replies tool_call(:chart, {}), 'sorry'
          seen = []
          result = run_loop([ChartTool], on_event: ->(kind, payload) { seen << payload if kind == :tool })

          assert_equal :finished, result[:reason]
          tool_result = last_result(script).tool_results.first
          assert tool_result.is_error
          assert_equal({ 'error' => "Invalid tool arguments: Parameter 'title' is required" },
                       JSON.parse(tool_result.text))
          assert seen.first[:is_error]
        end

        def test_a_dispatch_block_may_return_blocks_or_an_error_hash
          script = stub_replies tool_call(:any, { n: 1 }), tool_call(:any, { n: 2 }), 'done'
          run_loop([]) do |call|
            call.input['n'] == 1 ? Tool.image_url('https://x/a.png') : { error: 'second call failed' }
          end

          first = script.requests[1].messages.last.tool_results.first
          assert_equal [Block::Image], first.content.map(&:class)
          refute first.is_error
          second = last_result(script).tool_results.first
          assert second.is_error
          assert_equal '{"error":"second call failed"}', second.text
        end

        def test_a_hash_result_is_sent_as_json
          tool = Definition.new(:stats) { execute { |_| { count: 2, ok: true } } }
          script = stub_replies tool_call(:stats, {}), 'done'
          run_loop([tool])

          assert_equal '{"count":2,"ok":true}', last_result(script).text
        end

        def test_a_failing_exit_code_counts_for_the_loop_guard_without_is_error
          tool = Definition.new(:sh) { execute { |_| { exit_code: 1, stdout: 'FAIL' } } }
          calls = Array.new(4) { tool_call(:sh, {}) }
          stub_replies(*calls, 'done')
          result = run_loop([tool], loop_guard: { repeat_warn: 2 })

          refute_empty result[:loop_detections]
          refute(result[:messages].select { |m| m.role == :tool }.any? { |m| m.tool_results.first.is_error })
        end
      end
    end
  end
end
