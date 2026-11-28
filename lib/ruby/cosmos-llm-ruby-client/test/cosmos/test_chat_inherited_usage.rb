# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'cosmos/llm/test_helper'

# Usage a chat's tools spend on its behalf (subagents): InheritedUsage,
# Chat#inherited_usage and its place in ChatState.
class TestChatInheritedUsage < Minitest::Test
  include Cosmos::Llm::TestHelper

  Usage = Cosmos::Llm::Usage
  InheritedUsage = Cosmos::Llm::InheritedUsage

  # A tool that reports usage it spent, then answers.
  class Spender
    def to_anthropic_schema = { name: 'spender', description: 'Spends', input_schema: { type: 'object' } }

    def call(_input)
      InheritedUsage.report(Usage.new(prompt_tokens: 40, completion_tokens: 4, source: :provider), source: 'child')
      'spent'
    end
  end

  # A tool that reports usage, then asks a question.
  class Asker < Spender
    def to_anthropic_schema = { name: 'asker', description: 'Asks', input_schema: { type: 'object' } }

    def call(input)
      super
      Cosmos::Llm::HumanInput.ask('Sure?', confirm: true) ? 'yes' : 'no'
    end
  end

  def teardown
    clear_replies
    super
  end

  def new_chat(*tools) = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'k').with_tools(*tools)

  def test_usage_a_tool_reports_is_charged_to_the_chat
    stub_replies(reply(tool_call(:spender), usage: usage(prompt_tokens: 10, completion_tokens: 1)),
                 reply('done', usage: usage(prompt_tokens: 20, completion_tokens: 2)))
    chat = new_chat(Spender.new)
    chat.ask('go')

    assert_equal [70, 7], [chat.usage.prompt_tokens, chat.usage.completion_tokens]
    assert_equal [40, 4], [chat.inherited_usage.prompt_tokens, chat.inherited_usage.completion_tokens]
    assert_equal [30, 3], [chat.own_usage.prompt_tokens, chat.own_usage.completion_tokens]
    assert_equal ['child'], chat.inherited_usage_by_source.keys
  end

  def test_usage_reported_before_a_pause_is_charged_once_per_run
    stub_replies(tool_call(:asker), 'done')
    chat = new_chat(Asker.new)
    chat.ask('go')

    assert_equal 40, chat.inherited_usage.prompt_tokens
    chat.answer(chat.pending_questions.first.id, true)
    chat.complete

    assert_equal 80, chat.inherited_usage.prompt_tokens
  end

  def test_the_state_saves_it_and_leaves_it_out_when_empty
    chat = new_chat.add_inherited_usage(Usage.new(prompt_tokens: 5), source: :child)
    hash = JSON.parse(chat.to_json)

    assert_equal({ 'child' => Usage.new(prompt_tokens: 5).to_h }, hash['inherited_usage'])
    assert_equal 5, Cosmos::Llm::Chat.from_h(hash, api_key: 'k').inherited_usage.prompt_tokens
    refute new_chat.to_h.key?('inherited_usage')
    assert_predicate new_chat.inherited_usage, :empty?
  end

  def test_report_outside_a_chat_does_nothing
    assert_nil InheritedUsage.report(Usage.new(prompt_tokens: 1), source: 'x')
  end

  def test_charging_collects_even_when_the_block_raises
    chat = new_chat
    assert_raises(RuntimeError) do
      InheritedUsage.charging(chat) do
        InheritedUsage.report(Usage.new(prompt_tokens: 3), source: 'x')
        raise 'boom'
      end
    end

    assert_equal 3, chat.usage.prompt_tokens
  end
end
