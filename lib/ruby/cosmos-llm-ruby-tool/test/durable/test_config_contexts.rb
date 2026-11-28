# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    # A tenant's ConfigContext reaches the subagents and tools a chat or a
    # loop runs, on worker threads too, and never the default context.
    class TestConfigContexts < Minitest::Test
      include Cosmos::Llm::TestHelper

      SEEN = Queue.new

      # Records the context it runs in.
      class Probe < Tool::Base
        description 'Records the context'

        def execute
          SEEN << Cosmos::Llm.current_context
          'seen'
        end
      end

      # A subagent that calls the probe.
      class Helper < Agent
        description 'Helps'
        model 'gpt-4o', provider: :openai
        tools Probe
      end

      def setup
        SEEN.clear
      end

      def teardown
        clear_replies
        super
      end

      # The parent calls the probe and the helper together; the helper
      # calls the probe, then answers.
      def script
        stub_replies [tool_call(:probe), tool_call(:helper, task: 'x')], tool_call(:probe), 'yes', 'done'
      end

      def seen = Array.new(SEEN.size) { SEEN.pop }

      def test_a_chat_hands_its_context_to_tools_and_subagents_on_threads
        script
        tenant = Cosmos::Llm.context(name: 'tenant')
        chat = tenant.chat(provider: :openai, model: 'gpt-4o')
                     .with_tools(Probe.new, Helper.to_tool).with_tool_options(concurrency: :threads)

        assert_equal 'done', chat.ask('go').text
        contexts = seen
        assert_equal 2, contexts.size
        contexts.each { |ctx| assert_same tenant, ctx }
      end

      def test_a_loop_hands_its_client_context_to_tools_and_subagents
        script
        tenant = Cosmos::Llm.context(name: 'tenant')
        result = Tool::Loop.run(client: tenant.client(:openai, model: 'gpt-4o'), tools: [Probe, Helper], user: 'go',
                                tool_options: { concurrency: :threads })

        assert_equal 'done', result[:text]
        contexts = seen
        assert_equal 2, contexts.size
        contexts.each { |ctx| assert_same tenant, ctx }
        assert_same Cosmos::Llm.default_context, Cosmos::Llm.current_context
      end
    end
  end
end
