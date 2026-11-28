# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    # A subagent run as one of several concurrent tool calls: its usage
    # still reaches the parent, and its nesting depth is the parent's.
    class TestSubagentsConcurrency < Minitest::Test
      include Cosmos::Llm::TestHelper

      # A plain tool that runs beside the subagent.
      class Clock < Tool::Base
        description 'Tells the time'

        def execute
          sleep 0.05
          'noon'
        end
      end

      # The subagent.
      class Helper < Agent
        description 'Helps'
        model 'gpt-4o', provider: :openai
        instructions 'Answer in one word.'
      end

      def teardown
        clear_replies
        super
      end

      def spent(prompt, completion) = usage(prompt_tokens: prompt, completion_tokens: completion)

      # The parent's reply calls the clock and the helper together; the
      # helper makes the only request while the tools run.
      def script
        stub_replies(reply(tool_call(:clock), tool_call(:helper, task: 'x'), usage: spent(10, 1)),
                     reply('yes', usage: spent(5, 2)), reply('done', usage: spent(10, 1)))
      end

      def test_a_chat_running_tools_on_threads_keeps_the_subagent_usage
        script
        chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test')
                          .with_tools(Clock.new, Helper.to_tool).with_tool_options(concurrency: :threads)

        chat.ask('go')

        assert_equal [5, 2], [chat.inherited_usage.prompt_tokens, chat.inherited_usage.completion_tokens]
        assert_equal [25, 4], [chat.usage.prompt_tokens, chat.usage.completion_tokens]
        assert_equal %w[noon yes], chat.messages.select(&:tool_result?).map(&:text)
      end

      def test_a_loop_running_tools_on_threads_keeps_the_subagent_usage
        script
        result = Tool::Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [Clock, Helper], user: 'go',
                                tool_options: { concurrency: :threads })

        assert_equal 5, result[:chat].inherited_usage.prompt_tokens
        assert_equal [25, 4], [result[:usage].prompt_tokens, result[:usage].completion_tokens]
      end

      def test_the_nesting_depth_is_carried_to_the_worker
        seen = []
        probe = Tool.define(:probe, register: false) do
          execute { |_params| (seen << Thread.current[Agent::SubagentTool::DEPTH_KEY]) && 'ok' }
        end
        Thread.current[Agent::SubagentTool::DEPTH_KEY] = 2
        Cosmos::Llm::ToolPool.map([probe, probe], concurrency: :threads) { |tool| tool.call({}) }

        assert_equal [2, 2], seen
      ensure
        Thread.current[Agent::SubagentTool::DEPTH_KEY] = nil
      end
    end
  end
end
