# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'
%w[openai groq anthropic google].each { |p| require "cosmos/llm/providers/#{p}" }

module Cosmos
  module Llm
    module Tool
      class TestLoop < Minitest::Test
        include Cosmos::Llm::TestHelper

        FakeResponse = Struct.new(:text, :tool_use, :raw_tool_calls) do
          def tool_use?
            tool_use
          end

          def tool_calls
            raw_tool_calls
          end
        end

        class FakeClient
          attr_reader :requests

          def initialize(&responder)
            @requests = []
            @responder = responder
          end

          def completion(params)
            @requests << params
            @responder.call(params, @requests.length)
          end
        end

        def setup
          @echo_tool = Definition.new(:echo) do
            description 'Echoes input'
            parameter :value, type: :string, required: true
            execute { |params| "echoed:#{params[:value]}" }
          end
        end

        def test_returns_immediately_when_no_tool_use
          client = FakeClient.new { |_params, _n| FakeResponse.new('final answer', false, []) }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          assert_equal 'final answer', result[:text]
          assert_equal 1, result[:steps_taken]
          assert_equal 1, client.requests.length
        end

        # Scripted replies through a real client: the tool really runs, and
        # its result goes back in the chat-completions history.
        def test_dispatches_tool_calls_through_registry_by_name
          script = stub_replies tool_call(:echo, value: 'hello'), 'done'

          result = Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@echo_tool], user: 'hi',
                            max_steps: 5)

          assert_equal 'done', result[:text]
          assert_equal 2, result[:steps_taken]

          # Second request should carry the tool result with the dispatched value
          tool_message = script.requests[1].messages.last
          assert_equal({ role: 'tool', tool_call_id: 'call_1', content: 'echoed:hello' }, tool_message)
        end

        def test_a_rate_limited_turn_is_retried_and_the_run_goes_on
          script = stub_replies error(Cosmos::Llm::RateLimitError), tool_call(:echo, value: 'x'), 'done'

          result = Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@echo_tool], user: 'hi')

          assert_equal ['done', 2, :finished], result.values_at(:text, :steps_taken, :reason)
          assert_equal 3, script.requests.size
        end

        def test_accepts_a_registry_directly
          registry = Registry.new
          registry.register(@echo_tool)

          responses = [
            FakeResponse.new('', true, [{ 'id' => 'call_1', 'name' => 'echo', 'input' => { 'value' => 'x' } }]),
            FakeResponse.new('done', false, [])
          ]
          client = FakeClient.new { |_params, n| responses[n - 1] }

          result = Loop.run(client: client, tools: registry, user: 'hi', max_steps: 5)

          assert_equal 'done', result[:text]
        end

        def test_stops_at_max_steps_even_if_model_keeps_calling_tools
          call = { 'id' => 'call_1', 'name' => 'echo', 'input' => { 'value' => 'x' } }
          client = FakeClient.new { |_params, _n| FakeResponse.new('mid', true, [call]) }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 3)

          assert_equal 3, result[:steps_taken]
          assert_equal 3, client.requests.length
        end

        def test_unregistered_tool_call_raises_tool_not_found
          call = { 'id' => 'call_1', 'name' => 'nonexistent', 'input' => {} }
          client = FakeClient.new { |_params, n| n == 1 ? FakeResponse.new('', true, [call]) : FakeResponse.new('done', false, []) }

          assert_raises(ToolNotFoundError) do
            Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)
          end
        end

        def test_custom_dispatch_block_takes_priority_over_registry
          call = { 'id' => 'call_1', 'name' => 'echo', 'input' => { 'value' => 'x' } }
          responses = [
            FakeResponse.new('', true, [call]),
            FakeResponse.new('done', false, [])
          ]
          client = FakeClient.new { |_params, n| responses[n - 1] }

          seen = []
          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5) do |tool_call|
            seen << tool_call.name
            'custom result'
          end

          assert_equal [:echo], seen
          second_request = client.requests[1]
          tool_result_block = second_request[:messages].last[:content].first
          assert_equal 'custom result', tool_result_block['content']
          assert_equal 'done', result[:text]
        end

        def test_dispatch_error_is_captured_as_tool_error_content
          call = { 'id' => 'call_1', 'name' => 'echo', 'input' => { 'value' => 'x' } }
          responses = [
            FakeResponse.new('', true, [call]),
            FakeResponse.new('done', false, [])
          ]
          client = FakeClient.new { |_params, n| responses[n - 1] }

          Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5) do |_tool_call|
            raise StandardError, 'boom'
          end

          second_request = client.requests[1]
          tool_result_block = second_request[:messages].last[:content].first
          assert_match(/Tool error: boom/, tool_result_block['content'])
        end

        def test_sends_system_prompt_as_leading_message
          client = FakeClient.new { |_params, _n| FakeResponse.new('ok', false, []) }

          Loop.run(client: client, tools: [@echo_tool], user: 'hi', system: 'be nice', max_steps: 5)

          assert_equal [{ role: 'system', content: 'be nice' }, { role: 'user', content: 'hi' }],
                       client.requests.first[:messages]
          refute client.requests.first.key?(:system)
        end

        def test_omits_system_key_when_not_given
          client = FakeClient.new { |_params, _n| FakeResponse.new('ok', false, []) }

          Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          refute client.requests.first.key?(:system)
        end

        # --- history format ----------------------------------------------------

        class ProviderClient < FakeClient
          attr_reader :provider

          def initialize(provider, &)
            super(&)
            @provider = provider
          end
        end

        def two_step_responder
          lambda do |_params, n|
            if n == 1
              FakeResponse.new('thinking', true, [{ 'id' => 'call_1', 'name' => 'echo', 'input' => { 'value' => 'x' } }])
            else
              FakeResponse.new('done', false, [])
            end
          end
        end

        def test_openai_compatible_providers_get_chat_completions_history
          provider = Cosmos::Llm::Providers::Groq.new(api_key: 'k')
          client = ProviderClient.new(provider, &two_step_responder)

          Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          assistant, tool = client.requests.last[:messages].last(2)
          assert_equal 'assistant', assistant[:role]
          assert_equal 'thinking', assistant[:content]
          assert_equal [{ 'id' => 'call_1', 'type' => 'function',
                          'function' => { 'name' => 'echo', 'arguments' => '{"value":"x"}' } }],
                       assistant[:tool_calls]
          assert_equal({ role: 'tool', tool_call_id: 'call_1', content: 'echoed:x' }, tool)
          assert_equal 'function', client.requests.first[:tools].first[:type]
        end

        def test_openai_history_sends_null_content_when_the_model_said_nothing
          provider = Cosmos::Llm::Providers::OpenAI.new(api_key: 'k')
          responder = lambda do |_params, n|
            calls = [{ 'id' => 'c', 'name' => 'echo', 'input' => { 'value' => 'x' } }]
            n == 1 ? FakeResponse.new('', true, calls) : FakeResponse.new('done', false, [])
          end
          client = ProviderClient.new(provider, &responder)

          Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          assert_nil client.requests.last[:messages][1][:content]
        end

        def test_anthropic_and_google_get_content_block_history
          [Cosmos::Llm::Providers::Anthropic.new(api_key: 'k'),
           Cosmos::Llm::Providers::Google.new(api_key: 'k')].each do |provider|
            client = ProviderClient.new(provider, &two_step_responder)

            Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

            assistant, results = client.requests.last[:messages].last(2)
            assert_equal 'tool_use', assistant[:content].last['type']
            assert_equal({ 'type' => 'tool_result', 'tool_use_id' => 'call_1', 'content' => 'echoed:x' },
                         results[:content].first)
          end
        end

        def test_explicit_format_overrides_detection
          provider = Cosmos::Llm::Providers::Anthropic.new(api_key: 'k')
          client = ProviderClient.new(provider, &two_step_responder)

          Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5, format: :openai)

          assert_equal 'tool', client.requests.last[:messages].last[:role]
        end

        # --- stop reasons ----------------------------------------------------

        def test_reason_is_finished_when_the_model_stops_calling_tools
          client = FakeClient.new { |_params, _n| FakeResponse.new('done', false, []) }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          assert_equal :finished, result[:reason]
        end

        def test_reason_is_steps_when_the_cap_is_hit_mid_work
          call = { 'id' => 'call_1', 'name' => 'echo', 'input' => { 'value' => 'x' } }
          client = FakeClient.new { |_params, _n| FakeResponse.new('mid', true, [call]) }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 3)

          assert_equal :steps, result[:reason]
          assert_equal 3, result[:steps_taken]
        end

        def test_session_finish_ends_the_run_without_another_request
          call = { 'id' => 'call_1', 'name' => 'done', 'input' => {} }
          client = FakeClient.new { |_params, _n| FakeResponse.new('', true, [call]) }
          session = Session.new

          done_tool = Definition.new(:done) do
            description 'Finish'
            execute { 'done' }
          end

          result = Loop.run(client: client, tools: [done_tool], user: 'hi', max_steps: 5,
                            session: session) do |_tool_call|
            session.finish!('all set')
            'done'
          end

          assert_equal :finished, result[:reason]
          assert_equal 1, result[:steps_taken]
          # The run ends on the turn the tool finished, not the turn after.
          assert_equal 1, client.requests.length
          assert_equal ['all set'], session.notes
        end

        def test_budget_callback_stops_the_run
          call = { 'id' => 'call_1', 'name' => 'echo', 'input' => { 'value' => 'x' } }
          client = FakeClient.new { |_params, _n| FakeResponse.new('mid', true, [call]) }

          seen = []
          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 10,
                            budget: lambda { |usage, steps|
                              assert_instance_of Cosmos::Llm::Usage, usage
                              seen << steps
                              steps < 2
                            })

          assert_equal :budget, result[:reason]
          assert_equal 2, result[:steps_taken]
          assert_equal [1, 2], seen
        end

        def test_budget_is_not_consulted_when_the_model_stops_on_its_own
          client = FakeClient.new { |_params, _n| FakeResponse.new('done', false, []) }

          called = false
          Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5,
                   budget: ->(_usage) { called = true })

          refute called
        end

        # --- usage accounting ------------------------------------------------

        FakeUsage = Struct.new(:prompt_tokens, :completion_tokens, :total_tokens)

        UsageResponse = Struct.new(:text, :tool_use, :raw_tool_calls, :usage) do
          def tool_use?
            tool_use
          end

          def tool_calls
            raw_tool_calls
          end
        end

        def test_usage_accumulates_across_turns
          stub_replies reply(tool_call(:echo, value: 'x'), usage(prompt_tokens: 10, completion_tokens: 5)),
                       reply('done', usage(prompt_tokens: 20, completion_tokens: 4))

          result = Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@echo_tool], user: 'hi',
                            max_steps: 5)

          assert_equal 30, result[:usage][:prompt_tokens]
          assert_equal 9, result[:usage][:completion_tokens]
          assert_equal 39, result[:usage][:total_tokens]
          assert_equal :derived, result[:usage].source
          assert_equal 2, result[:steps_taken]
        end

        def test_budget_with_one_argument_receives_the_usage_so_far
          call = { 'id' => 'call_1', 'name' => 'echo', 'input' => { 'value' => 'x' } }
          client = FakeClient.new { |_params, _n| UsageResponse.new('', true, [call], FakeUsage.new(10, 5, 15)) }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 10,
                            budget: ->(usage) { usage.total_tokens.to_i < 30 })

          assert_equal :budget, result[:reason]
          assert_equal 30, result[:usage].total_tokens
        end

        def test_usage_tolerates_a_provider_that_reports_none
          client = FakeClient.new { |_params, _n| FakeResponse.new('done', false, []) }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          assert_nil result[:usage].total_tokens, 'an unreported count is nil, not 0'
          assert result[:usage].empty?
          assert_equal 1, result[:steps_taken]
        end

        def test_usage_reads_a_hash_shaped_usage_block
          hash_usage = UsageResponse.new('done', false, [], { 'prompt_tokens' => 7, 'total_tokens' => 9 })
          client = FakeClient.new { |_params, _n| hash_usage }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          assert_equal 7, result[:usage][:prompt_tokens]
          assert_equal 9, result[:usage][:total_tokens]
        end

        # --- events ----------------------------------------------------------

        def test_usage_reads_anthropic_keys
          usage = { 'input_tokens' => 12, 'output_tokens' => 4 }
          client = FakeClient.new { |_params, _n| UsageResponse.new('done', false, [], usage) }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          assert_equal 12, result[:usage].prompt_tokens
          assert_equal 4, result[:usage][:completion_tokens]
          assert_equal 16, result[:usage][:total_tokens]
        end

        def test_usage_reads_gemini_keys
          usage = { 'promptTokenCount' => 3, 'candidatesTokenCount' => 2, 'totalTokenCount' => 6 }
          client = FakeClient.new { |_params, _n| UsageResponse.new('done', false, [], usage) }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          assert_equal 3, result[:usage][:prompt_tokens]
          assert_equal 6, result[:usage][:total_tokens]
        end

        def test_on_event_reports_tool_calls_and_final_text
          call = { 'id' => 'call_1', 'name' => 'echo', 'input' => { 'value' => 'hello' } }
          responses = [
            FakeResponse.new('', true, [call]),
            FakeResponse.new('all done', false, [])
          ]
          client = FakeClient.new { |_params, n| responses[n - 1] }

          events = []
          Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5,
                   on_event: ->(kind, payload) { events << [kind, payload] })

          assert_equal %i[tool text], events.map(&:first)
          assert_equal :echo, events[0][1][:name]
          assert_equal 'echoed:hello', events[0][1][:result]
          assert_equal 'all done', events[1][1]
        end

        def test_messages_are_returned_for_inspection
          client = FakeClient.new { |_params, _n| FakeResponse.new('done', false, []) }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5)

          assert_equal [{ role: 'user', content: 'hi' }], result[:messages]
        end

        # --- loop guard ------------------------------------------------------

        def looping_tools
          run = Definition.new(:run) do
            parameter :command, type: :string, required: true
            execute { |_params| raise 'tests failed' }
          end
          cat = Definition.new(:cat) do
            effect :read_only
            parameter :path, type: :string, required: true
            execute { |_params| 'contents' }
          end
          [run, cat]
        end

        def cargo_test(id)
          FakeResponse.new('', true, [{ 'id' => "c#{id}", 'name' => 'run', 'input' => { 'command' => 'cargo test' } }])
        end

        def reminder_texts(messages)
          messages.flat_map do |m|
            next [] unless m[:role] == 'user'

            texts = m[:content].is_a?(Array) ? m[:content].filter_map { |b| b['text'] } : [m[:content]]
            texts.grep(/<system-reminder>/)
          end
        end

        def test_a_repeated_failing_call_is_warned_about_then_halted
          script = (0...4).map { |i| cargo_test(i) }
          read = { 'id' => 'r', 'name' => 'cat', 'input' => { 'path' => 'src/lib.rs' } }
          script << FakeResponse.new('', true, [read])
          script.concat((4...8).map { |i| cargo_test(i) })
          script << FakeResponse.new('never reached', false, [])
          client = FakeClient.new { |_params, n| script[n - 1] }
          events = []

          result = Loop.run(client: client, tools: looping_tools, user: 'fix the tests', max_steps: 20,
                            loop_guard: :halt, on_event: ->(kind, payload) { events << [kind, payload] })

          assert_equal :loop_detected, result[:reason]
          assert_equal 9, result[:steps_taken]
          # One reminder, inside the fourth failure's tool-result turn, after the result.
          reminders = result[:messages].each_index.select { |i| reminder_texts([result[:messages][i]]).any? }
          assert_equal 1, reminders.length
          turn = result[:messages][reminders.first][:content]
          assert_equal(%w[tool_result text], turn.map { |b| b['type'] })
          assert_includes turn.last['text'], 'cargo test'

          kinds = events.map(&:first).grep(/loop/)
          assert_equal %i[loop_warned loop_halted], kinds
          warned = events.find { |k, _| k == :loop_warned }[1]
          halted = events.find { |k, _| k == :loop_halted }[1]
          assert_equal 4, warned['count']
          assert_equal 8, halted['count']
          assert_equal 'halt', halted['action']
          assert_equal [4, 8], result[:loop_detections].map(&:count)
        end

        def test_the_default_guard_only_warns_and_off_is_silent
          script = (0...8).map { |i| cargo_test(i) } << FakeResponse.new('giving up', false, [])

          client = FakeClient.new { |_params, n| script[n - 1] }
          result = Loop.run(client: client, tools: looping_tools, user: 'fix', max_steps: 20)
          assert_equal :finished, result[:reason]
          assert_equal 3, reminder_texts(result[:messages]).length # repeat 4, consecutive 5, repeat 8

          client = FakeClient.new { |_params, n| script[n - 1] }
          result = Loop.run(client: client, tools: looping_tools, user: 'fix', max_steps: 20, loop_guard: :off)
          assert_empty reminder_texts(result[:messages])
          assert_empty result[:loop_detections]
        end

        def test_openai_history_gets_the_reminder_as_a_user_message
          script = (0...4).map { |i| cargo_test(i) } << FakeResponse.new('ok', false, [])
          client = FakeClient.new { |_params, n| script[n - 1] }

          result = Loop.run(client: client, tools: looping_tools, user: 'fix', max_steps: 20, format: :openai)

          at = result[:messages].index { |m| m[:role] == 'user' && m[:content].to_s.include?('<system-reminder>') }
          refute_nil at
          assert_equal 'tool', result[:messages][at - 1][:role]
        end

        def test_a_non_zero_exit_code_counts_as_a_failure
          exec = Definition.new(:exec) do
            parameter :command, type: :string, required: true
            execute { |params| { success: false, command: params[:command], exit_code: 1 } }
          end
          script = (0...4).map do |i|
            FakeResponse.new('', true, [{ 'id' => "c#{i}", 'name' => 'exec', 'input' => { 'command' => 'make' } }])
          end
          script << FakeResponse.new('ok', false, [])
          client = FakeClient.new { |_params, n| script[n - 1] }

          result = Loop.run(client: client, tools: [exec], user: 'build', max_steps: 20)

          assert_equal [:repeated_failure], result[:loop_detections].map(&:trigger)
        end

        def test_successful_mutating_calls_never_trip_the_guard
          script = (0...12).map { |i| cargo_test(i) } << FakeResponse.new('ok', false, [])
          client = FakeClient.new { |_params, n| script[n - 1] }

          result = Loop.run(client: client, tools: [@echo_tool], user: 'x', max_steps: 20, loop_guard: :halt) do |_call|
            'passed'
          end

          assert_equal :finished, result[:reason]
          assert_empty result[:loop_detections]
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
