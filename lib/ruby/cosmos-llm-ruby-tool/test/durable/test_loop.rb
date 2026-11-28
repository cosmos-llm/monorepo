# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # Tool::Loop against a real client answered by the scripted provider.
      # The per-provider wire history is in test_loop_wire_history.rb.
      class TestLoop < Minitest::Test
        include Cosmos::Llm::TestHelper

        def setup
          @echo_tool = Definition.new(:echo) do
            description 'Echoes input'
            parameter :value, type: :string, required: true
            execute { |params| "echoed:#{params[:value]}" }
          end
        end

        def client(provider = :openai, model: 'gpt-4o')
          Cosmos::Llm.new(provider, model: model)
        end

        def run_loop(**, &)
          Loop.run(client: client, tools: [@echo_tool], user: 'hi', max_steps: 5, **, &)
        end

        def echo(value = 'x', id: nil) = tool_call(:echo, { value: value }, id: id)

        def test_returns_immediately_when_no_tool_use
          script = stub_replies 'final answer'

          result = run_loop

          assert_equal 'final answer', result[:text]
          assert_equal 1, result[:steps_taken]
          assert_equal 1, script.requests.length
        end

        def test_reported_messages_start_with_the_system_prompt_sent
          script = stub_replies 'ok'
          run = Loop.start(client: client, tools: [@echo_tool], user: 'hi', system: 'Be terse.')
          run.chat.with_extra_instructions(:index, 'Skills: none.')
          result = run.complete

          assert_equal "Be terse.\n\nSkills: none.", script.requests[0].messages.first.text
          assert_equal "Be terse.\n\nSkills: none.", result[:messages].first.text
        end

        def test_dispatches_tool_calls_through_registry_by_name
          script = stub_replies echo('hello'), 'done'

          result = run_loop

          assert_equal 'done', result[:text]
          assert_equal 2, result[:steps_taken]

          # The second request carries the tool result, answering the call by its id.
          call_turn, tool_message = script.requests[1].messages.last(2)
          assert_equal :tool, tool_message.role
          assert_equal call_turn.tool_calls.first.id, tool_message.tool_result_id
          assert_equal 'echoed:hello', tool_message.text
          refute tool_message.tool_results.first.is_error
          assert Cosmos::Llm::History.valid?(script.requests[1].messages)
        end

        def test_a_rate_limited_turn_is_retried_and_the_run_goes_on
          script = stub_replies error(Cosmos::Llm::RateLimitError), echo, 'done'

          result = run_loop(max_steps: 10)

          assert_equal ['done', 2, :finished], result.values_at(:text, :steps_taken, :reason)
          assert_equal 3, script.requests.size
        end

        def test_accepts_a_registry_directly
          registry = Registry.new
          registry.register(@echo_tool)
          stub_replies echo, 'done'

          result = Loop.run(client: client, tools: registry, user: 'hi', max_steps: 5)

          assert_equal 'done', result[:text]
        end

        def test_offers_the_tools_lowered_for_the_protocol
          script = stub_replies 'ok'

          run_loop

          tool = script.last_request.tools.first
          assert_equal 'echo', tool.dig('function', 'name') || tool['name']
        end

        def test_stops_at_max_steps_even_if_model_keeps_calling_tools
          script = stub_replies echo, echo, echo

          result = run_loop(max_steps: 3)

          assert_equal 3, result[:steps_taken]
          assert_equal 3, script.requests.length
        end

        def test_unregistered_tool_call_raises_tool_not_found
          stub_replies tool_call(:nonexistent), 'done'

          assert_raises(ToolNotFoundError) { run_loop }
        end

        def test_custom_dispatch_block_takes_priority_over_registry
          script = stub_replies echo(id: 'call_9'), 'done'

          seen = []
          result = run_loop do |tool_call|
            seen << tool_call
            'custom result'
          end

          assert_equal [:echo], seen.map(&:name)
          assert_equal 'call_9', seen.first.provider_id
          assert_equal 'custom result', script.requests[1].messages.last.text
          assert_equal 'done', result[:text]
        end

        def test_dispatch_error_is_captured_as_tool_error_content
          script = stub_replies echo, 'done'

          run_loop { |_tool_call| raise StandardError, 'boom' }

          result = script.requests[1].messages.last.tool_results.first
          assert_equal({ 'error' => 'boom', 'type' => 'StandardError' }, JSON.parse(result.text))
          assert result.is_error
        end

        def test_sends_system_prompt_as_leading_message
          script = stub_replies 'ok'

          result = run_loop(system: 'be nice')

          sent = script.requests.first.messages
          assert_equal([[:system, 'be nice'], [:user, 'hi']], sent.map { |m| [m.role, m.text] })
          assert_nil script.requests.first.extra['system']
          assert_equal sent, result[:messages].first(2)
        end

        def test_omits_system_message_when_not_given
          script = stub_replies 'ok'

          run_loop

          assert_equal [:user], script.requests.first.messages.map(&:role)
        end

        # The scripted provider intercepts :anthropic too. Before the
        # neutral history, the loop chose a format from the provider class
        # and wrote chat-completions hashes here.
        def test_an_intercepted_anthropic_client_gets_neutral_history
          script = stub_replies echo, 'done'

          Loop.run(client: client(:anthropic, model: 'claude-sonnet-4-6'), tools: [@echo_tool], user: 'hi')

          history = script.requests[1].messages
          assert(history.all?(Cosmos::Llm::Message))
          assert_equal %i[user assistant tool], history.map(&:role)
          wire = Cosmos::Llm::Protocols::AnthropicMessages.render(history)['messages']
          assert_equal(%w[user assistant user], wire.map { |m| m['role'] })
          assert_equal 'tool_result', wire.last['content'].first['type']
        end

        def test_format_and_schema_are_ignored
          script = stub_replies echo, 'done'

          result = run_loop(format: :anthropic, schema: :anthropic)

          assert_equal 'done', result[:text]
          assert_equal :tool, script.requests[1].messages.last.role
        end

        def test_a_client_without_reply_is_refused
          error = assert_raises(ArgumentError) { Loop.run(client: Object.new, tools: [@echo_tool], user: 'hi') }
          assert_match(/Cosmos::Llm::Client/, error.message)
        end

        # --- stop reasons ----------------------------------------------------

        def test_reason_is_finished_when_the_model_stops_calling_tools
          stub_replies 'done'

          assert_equal :finished, run_loop[:reason]
        end

        def test_reason_is_steps_when_the_cap_is_hit_mid_work
          stub_replies echo, echo, echo

          result = run_loop(max_steps: 3)

          assert_equal :steps, result[:reason]
          assert_equal 3, result[:steps_taken]
        end

        def test_session_finish_ends_the_run_without_another_request
          script = stub_replies tool_call(:done)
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
          assert_equal 1, script.requests.length
          assert_equal ['all set'], session.notes
        end

        def test_budget_callback_stops_the_run
          stub_replies echo, echo

          seen = []
          result = run_loop(max_steps: 10, budget: lambda { |usage, steps|
            assert_instance_of Cosmos::Llm::Usage, usage
            seen << steps
            steps < 2
          })

          assert_equal :budget, result[:reason]
          assert_equal 2, result[:steps_taken]
          assert_equal [1, 2], seen
        end

        def test_budget_is_not_consulted_when_the_model_stops_on_its_own
          stub_replies 'done'

          called = false
          run_loop(budget: ->(_usage) { called = true })

          refute called
        end

        # --- usage accounting ------------------------------------------------

        def test_usage_accumulates_across_turns
          stub_replies reply(echo, usage(prompt_tokens: 10, completion_tokens: 5)),
                       reply('done', usage(prompt_tokens: 20, completion_tokens: 4))

          result = run_loop

          assert_equal 30, result[:usage][:prompt_tokens]
          assert_equal 9, result[:usage][:completion_tokens]
          assert_equal 39, result[:usage][:total_tokens]
          assert_equal :derived, result[:usage].source
          assert_equal 2, result[:steps_taken]
        end

        def test_budget_with_one_argument_receives_the_usage_so_far
          turn = reply(echo, usage(prompt_tokens: 10, completion_tokens: 5))
          stub_replies turn, turn

          result = run_loop(max_steps: 10, budget: ->(usage) { usage.total_tokens.to_i < 30 })

          assert_equal :budget, result[:reason]
          assert_equal 30, result[:usage].total_tokens
        end

        # --- events ----------------------------------------------------------

        def test_on_event_reports_tool_calls_and_final_text
          stub_replies echo('hello'), 'all done'

          events = []
          run_loop(on_event: ->(kind, payload) { events << [kind, payload] })

          assert_equal %i[tool text run_verdict], events.map(&:first)
          assert_equal :echo, events[0][1][:name]
          assert_equal 'echoed:hello', events[0][1][:result]
          assert_equal 'all done', events[1][1]
          assert_equal :done, events[2][1].completion.type
        end

        def test_messages_and_the_chat_are_returned
          stub_replies 'done', 'and more'

          result = run_loop

          assert_equal([[:user, 'hi'], [:assistant, 'done']], result[:messages].map { |m| [m.role, m.text] })
          assert_equal 'and more', result[:chat].ask('go on').text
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

        def cargo_test = tool_call(:run, command: 'cargo test')

        def reminders(messages)
          messages.each_index.select do |i|
            messages[i].role == :user && messages[i].text.include?('<system-reminder>')
          end
        end

        def test_a_repeated_failing_call_is_warned_about_then_halted
          script = Array.new(4) { cargo_test }
          script << tool_call(:cat, path: 'src/lib.rs')
          script.concat(Array.new(4) { cargo_test })
          stub_replies(*script)
          events = []

          result = Loop.run(client: client, tools: looping_tools, user: 'fix the tests', max_steps: 20,
                            loop_guard: :halt, on_event: ->(kind, payload) { events << [kind, payload] })

          assert_equal :loop_detected, result[:reason]
          assert_equal 9, result[:steps_taken]
          # One reminder: a user message right after the fourth failure's result.
          at = reminders(result[:messages])
          assert_equal 1, at.length
          assert_equal :tool, result[:messages][at.first - 1].role
          assert_includes result[:messages][at.first].text, 'cargo test'
          assert Cosmos::Llm::History.valid?(result[:messages])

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
          script = Array.new(8) { cargo_test } << 'giving up'

          stub_replies(*script)
          result = Loop.run(client: client, tools: looping_tools, user: 'fix', max_steps: 20)
          assert_equal :finished, result[:reason]
          assert_equal 3, reminders(result[:messages]).length # repeat 4, consecutive 5, repeat 8
          clear_replies

          stub_replies(*script)
          result = Loop.run(client: client, tools: looping_tools, user: 'fix', max_steps: 20, loop_guard: :off)
          assert_empty reminders(result[:messages])
          assert_empty result[:loop_detections]
        end

        def test_a_non_zero_exit_code_counts_as_a_failure
          exec = Definition.new(:exec) do
            parameter :command, type: :string, required: true
            execute { |params| { success: false, command: params[:command], exit_code: 1 } }
          end
          stub_replies(*Array.new(4) { tool_call(:exec, command: 'make') }, 'ok')

          result = Loop.run(client: client, tools: [exec], user: 'build', max_steps: 20)

          assert_equal [:repeated_failure], result[:loop_detections].map(&:trigger)
        end

        def test_successful_mutating_calls_never_trip_the_guard
          stub_replies(*Array.new(12) { cargo_test }, 'ok')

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
