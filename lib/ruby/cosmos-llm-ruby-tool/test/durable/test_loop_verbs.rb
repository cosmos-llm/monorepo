# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # Loop.start and its verbs, and Tool.halt in a run and in a Chat.
      class TestLoopVerbs < Minitest::Test
        include Cosmos::Llm::TestHelper

        # A class tool that files a ticket and ends the turn.
        class FileTicket < Base
          description 'Files a ticket'
          string :summary, required: true

          def execute(summary:) = halt("Filed: #{summary}")
        end

        def setup
          @echo = Definition.new(:echo) do
            description 'Echoes input'
            parameter :value, type: :string, required: true
            execute { |params| "echoed:#{params[:value]}" }
          end
        end

        def teardown
          clear_replies
          super
        end

        def start(**, &)
          Loop.start(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@echo, FileTicket], user: 'hi',
                     max_steps: 5, **, &)
        end

        def echo(value) = tool_call(:echo, value: value)

        def test_run_is_start_then_complete
          stub_replies(echo('a'), 'done')
          run = start

          assert_nil run.reason
          assert_equal ['done', 2, :finished], run.complete.values_at(:text, :steps_taken, :reason)
          assert_predicate run, :done?
        end

        def test_generate_runs_no_tools_and_run_tools_answers_the_turn
          script = stub_replies(echo('a'), 'done')
          run = start
          reply = run.generate

          assert_equal [[:echo], 1, nil], [reply.tool_calls.map { |c| c.name.to_sym }, script.requests.size, run.reason]
          assert_equal ['echoed:a'], run.run_tools.map(&:text)
          assert_equal 'done', run.generate.text
          assert_equal :finished, run.reason
        end

        def test_step_alternates_and_returns_nil_when_done
          stub_replies(echo('a'), 'done')
          run = start
          moves = []
          while (move = run.step)
            moves << move.class
          end

          assert_equal [Cosmos::Llm::Message, Array, Cosmos::Llm::Message], moves
          assert_equal :finished, run.result[:reason]
        end

        def test_the_step_cap_is_checked_after_the_tool_turn
          stub_replies(echo('a'), echo('b'))
          run = start(max_steps: 2)
          run.step while !run.done? && run.steps_taken < 3

          assert_equal [:steps, 2], [run.reason, run.steps_taken]
          assert_nil run.step
        end

        def test_the_session_and_budget_are_checked_inside_the_tool_turn
          stub_replies(echo('a'), 'unused')
          run = start(budget: ->(_usage, steps) { steps < 1 })
          run.generate
          run.run_tools

          assert_equal :budget, run.reason
        end

        def test_generate_with_open_calls_raises
          stub_replies(echo('a'))
          run = start.tap(&:generate)

          assert_raises(Cosmos::Llm::HistoryError) { run.generate }
        end

        def test_a_halt_ends_the_run_as_finished_with_no_further_request
          script = stub_replies(tool_call(:file_ticket, summary: 'disk full'))
          events = []
          result = start(events: events).complete

          assert_equal [:finished, 1, 'Filed: disk full'], result.values_at(:reason, :steps_taken, :halted)
          assert_equal 1, script.requests.size
          assert_equal({ 'type' => 'finished' }, events.find { |e| e['type'] == 'turn_finished' }['stop'])
        end

        def test_a_halted_run_leaves_a_halted_chat
          stub_replies(tool_call(:file_ticket, summary: 'x'))
          chat = start.complete[:chat]

          assert_predicate chat, :halted?
          assert_equal 'Filed: x', chat.messages.last.text
        end

        def test_other_calls_of_the_turn_still_run
          stub_replies(reply(Cosmos::Llm::Block::ToolUse.new(id: 'f', name: 'file_ticket', input: { 'summary' => 's' }),
                             Cosmos::Llm::Block::ToolUse.new(id: 'e', name: 'echo', input: { 'value' => 'v' })))
          result = start.complete

          assert_equal ['Filed: s', 'echoed:v'], result[:messages].select { |m| m.role == :tool }.map(&:text)
          assert_equal :finished, result[:reason]
        end

        def test_a_dispatch_block_can_halt
          stub_replies(echo('a'))
          result = start { |_call| Tool.halt('stop here') }.complete

          assert_equal [:finished, 'stop here'], result.values_at(:reason, :halted)
        end

        def test_a_halting_definition_in_a_chat
          script = stub_replies(tool_call(:file_ticket, summary: 'leak'))
          chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test').with_tools(FileTicket)
          result = chat.ask('file it')

          assert_equal ['Filed: leak', :halted, 1], [result.text, chat.phase, script.requests.size]
        end

        def test_halt_holds_what_the_tool_returned
          assert_equal({ 'id' => 1 }, Tool.halt({ 'id' => 1 }).content)
          assert_equal '', Tool.halt.content
          assert_kind_of Halt, FileTicket.new.call(summary: 'x')
        end
      end
    end
  end
end
