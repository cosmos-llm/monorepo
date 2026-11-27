# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # Tool::Loop with +stream: true+: each turn streams, chunks reach
      # +on_event+ as +:delta+, and the turn is read from the Message.
      class TestLoopStreaming < Minitest::Test
        include Cosmos::Llm::TestHelper

        def setup
          @echo = Definition.new(:echo) do
            description 'Echoes input'
            parameter :value, type: :string, required: true
            execute { |params| "echoed:#{params[:value]}" }
          end
        end

        # Two turns, streamed word by word by the scripted provider.
        def stub_turns
          echo = tool_call(:echo, value: 'x')
          stub_replies reply('Let me echo.', echo, usage(prompt_tokens: 3, completion_tokens: 1)),
                       reply('Done.', usage(prompt_tokens: 5, completion_tokens: 2))
        end

        def run_loop(events)
          Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@echo], user: 'hi', max_steps: 5,
                   stream: true, on_event: ->(kind, payload) { events << [kind, payload] })
        end

        def test_streams_each_turn_and_runs_the_tools
          stub_turns
          events = []
          result = run_loop(events)

          assert_equal 'Done.', result[:text]
          deltas = events.filter_map { |kind, chunk| chunk.text if kind == :delta }

          assert_equal ['Let', ' me', ' echo.', 'Done.'], deltas.reject(&:empty?)
          assert_equal 'echoed:x', events.find { |k, _| k == :tool }[1][:result]
        end

        def test_history_is_the_streamed_message_and_its_result
          script = stub_turns
          run_loop([])
          assistant, result = script.last_request.messages.last(2)
          call = assistant.tool_calls.first

          assert_equal 'Let me echo.', assistant.text
          assert_equal 'call_1', call.provider_id
          assert_equal call.id, result.tool_result_id
          assert_equal 'echoed:x', result.text
        end

        def test_usage_comes_from_the_streamed_message
          stub_turns
          result = run_loop([])

          assert_equal 11, result[:usage].total_tokens
        end
      end
    end
  end
end
