# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # The ask_user tool, in a Chat.
      class TestAskUser < Minitest::Test
        include Cosmos::Llm::TestHelper

        def teardown
          clear_replies
          super
        end

        def new_chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'k').with_tools(Tool.ask_user_tool)

        def asked(*replies, **args)
          stub_replies(tool_call(:ask_user, prompt: 'Which palette?', **args), *replies)
          new_chat.tap { |c| c.ask('pick') }
        end

        def result(chat) = chat.messages.find(&:tool_result?).then { |m| [m.tool_results.first.is_error, m.text] }

        def test_options_make_a_choice_and_the_answer_is_the_response
          chat = asked('ok', options: %w[dusk neon], key: 'palette', scope: 'conversation')
          question = chat.pending_questions.first

          assert_equal [:choice, 'palette', :conversation], [question.kind, question.key, question.scope]
          chat.answer(question, 'neon').complete

          error, text = result(chat)

          assert_equal [false, { 'values' => 'neon', 'responded_by' => 'user' }], [error, JSON.parse(text)]
        end

        def test_a_form_without_a_schema_takes_anything
          chat = asked('ok')
          chat.answer(chat.pending_questions.first, { 'any' => [1] }).complete

          assert_equal({ 'any' => [1] }, JSON.parse(result(chat).last)['values'])
        end

        def test_a_decline_is_an_error_result_naming_why
          chat = asked('ok', kind: 'confirmation')
          chat.decline(chat.pending_questions.first, reason: 'busy')
          chat.complete

          assert_equal [true, 'the user declined to answer: busy'], result(chat)
        end

        def test_bad_arguments_are_an_error_result
          chat = asked('ok', kind: 'choice')

          assert_equal [true, 'a choice needs options'], result(chat)
        end

        def test_the_tool_is_read_only
          assert_equal :read_only, Tool.ask_user_tool.call_effect({})
          assert_equal ASK_USER_TOOL, Tool.ask_user_tool.name.to_s
        end
      end
    end
  end
end
