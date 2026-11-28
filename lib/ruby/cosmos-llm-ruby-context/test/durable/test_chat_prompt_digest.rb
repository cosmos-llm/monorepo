# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Context
      # A Chat whose system prompt is a PromptPlan reports the plan's digest
      # and cache drift on the instrumentation bus (1101 item 5), with no
      # prompt text in the event.
      class TestChatPromptDigest < Minitest::Test
        include Cosmos::Llm::TestHelper

        def setup
          @events = []
          @subscription = Cosmos::Llm.subscribe('prompt_digest') { |event| @events << event }
        end

        def teardown
          Cosmos::Llm.unsubscribe(@subscription)
          clear_replies
          Cosmos::Llm::Instrumentation.reset!
          super
        end

        def plan(memory)
          PromptPlan.new(sections: [PromptSection.text(:base, 'You are a careful agent.', label: 'base'),
                                    PromptSection.text(:memory, memory, label: 'prefs')]).ordered
        end

        def chat = Cosmos::Llm.chat(provider: :scripted, model: 'gpt-4o')

        def test_a_changed_section_is_named_in_the_drift
          c = chat.with_prompt_plan(plan('The user prefers tabs.'))
          c.with_prompt_plan(plan('The user prefers tabs.'))
          c.with_prompt_plan(plan('The user prefers spaces.'))

          assert_equal(%w[miss hit miss], @events.map { |e| e.payload.drift['status'] })
          assert_equal [{ 'kind' => 'memory', 'label' => 'prefs', 'index' => 1, 'change' => 'changed' }],
                       @events.last.payload.drift['changed']
          assert_equal plan('The user prefers spaces.').digest.to_h, @events.last.payload.digest
        end

        def test_the_event_carries_no_prompt_text
          chat.with_prompt_plan(plan('The user prefers tabs.'))
          json = @events.last.to_h.to_json

          refute_includes json, 'careful'
          refute_includes json, 'tabs'
        end

        def test_the_system_prompt_is_the_rendered_plan
          c = chat.with_prompt_plan(plan('The user prefers tabs.'))

          assert_equal plan('The user prefers tabs.').render, c.completion_request.messages.first.text
        end

        def test_drift_from_a_digest_saved_before_a_restore
          saved = plan('The user prefers tabs.').digest.to_h
          restored = Cosmos::Llm::Chat.from_h(chat.to_h)
          drift = restored.report_prompt_digest(plan('The user prefers tabs.').digest, previous: saved)

          assert_equal({ 'status' => 'hit' }, drift)
        end
      end
    end
  end
end
