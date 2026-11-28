# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # Loop.run(cancel:): an interrupted run ends with :interrupted and a
      # valid history (Rust 090).
      class TestLoopCancel < Minitest::Test
        include Cosmos::Llm::TestHelper

        def setup
          @token = Cosmos::Llm::CancelToken.new
          @ran = []
          @first = tool(:first) { |_| @token.cancel && 'first done' }
          @second = tool(:second) { |_| 'second done' }
        end

        def teardown
          clear_replies
          super
        end

        def tool(name, &body)
          ran = @ran
          Definition.new(name) do
            description "The #{name} tool"
            execute do |params|
              ran << name
              body.call(params)
            end
          end
        end

        def run_loop(tools = [@first, @second], **)
          @events = []
          Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: tools, user: 'go', cancel: @token,
                   events: @events, **)
        end

        def two_calls = reply(tool_call(:first), tool_call(:second))

        def tool_texts(result) = result[:messages].select(&:tool_result?).map(&:text)

        def test_a_cancel_between_calls_interrupts_the_rest
          script = stub_replies(two_calls, 'unused')
          result = run_loop

          assert_equal :interrupted, result[:reason]
          assert_equal ['first done', '{"error":"Interrupted by user"}'], tool_texts(result)
          assert_equal %i[first], @ran
          assert_equal 1, script.requests.size
          clear_replies
        end

        def test_the_history_stays_valid_and_the_chat_continues
          stub_replies(two_calls, 'later')
          chat = run_loop[:chat]

          assert_nil Cosmos::Llm::History.validate!(chat.messages)
          assert_equal 'later', chat.ask('carry on').text
        end

        def test_the_turn_finishes_as_interrupted
          stub_replies(two_calls)
          run_loop

          assert_equal({ 'type' => 'interrupted' }, @events.find { |e| e['type'] == 'turn_finished' }['stop'])
          refute(@events.any? { |e| e['type'] == 'error' })
        end

        def test_a_tool_that_checks_the_token_stops
          stub_replies(two_calls)
          stopping = tool(:first) { |_| @token.cancel && Cosmos::Llm::CancelToken.check! }
          result = run_loop([stopping, @second])

          assert_equal ['{"error":"Interrupted by user"}'] * 2, tool_texts(result)
        end

        def test_a_cancelled_stream_keeps_its_text
          stub_replies('one two three four')
          on_event = ->(kind, _) { @token.cancel if kind == :delta }
          result = run_loop(stream: true, on_event: on_event)

          assert_equal :interrupted, result[:reason]
          assert_predicate result[:chat].messages.last, :cancelled?
          assert_equal 'one', result[:chat].messages.last.text
        end

        def test_a_token_cancelled_before_the_run_makes_no_request
          script = stub_replies('unused')
          @token.cancel

          assert_equal :interrupted, run_loop[:reason]
          assert_empty script.requests
          clear_replies
        end
      end
    end
  end
end
