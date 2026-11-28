# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # Loop.run(context_budget:): results cut on the wire, whole in the run.
      class TestLoopContextBudget < Minitest::Test
        include Cosmos::Llm::TestHelper

        def setup
          @dump = Definition.new(:dump) do
            description 'Dumps a log'
            execute { |_params| (1..20_000).map { |i| "log line #{i}" }.join("\n") }
          end
        end

        def teardown
          clear_replies
          super
        end

        def run_loop(**)
          Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@dump], user: 'go', max_steps: 5, **)
        end

        def sent_result(script) = script.last_request.messages.flat_map(&:tool_results).first.text

        def test_a_big_result_is_cut_on_the_wire_and_whole_in_the_run
          script = stub_replies(tool_call(:dump), 'done')

          result = run_loop(context_budget: { per_result: 1_000 })

          assert_operator sent_result(script).length, :<=, 4_000
          assert sent_result(script).end_with?('log line 20000')
          assert_equal 20_000, result[:messages].find(&:tool_result?).text.lines.size
        end

        def test_without_a_budget_the_result_goes_whole
          script = stub_replies(tool_call(:dump), 'done')

          run_loop

          assert_equal 20_000, sent_result(script).lines.size
        end
      end
    end
  end
end
