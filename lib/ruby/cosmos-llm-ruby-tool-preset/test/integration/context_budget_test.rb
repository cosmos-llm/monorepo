# frozen_string_literal: true

require_relative 'integration_helper'
require 'cosmos/llm/test_helper'

module PresetIntegration
  # A spilled result passes a chat's context budget as it is: the budget
  # cuts results on the wire, and a spill stand-in is already short and
  # points at the file, so cutting it again would lose the path.
  class ContextBudgetTest < Minitest::Test
    include Helpers
    include Cosmos::Llm::TestHelper

    def teardown
      clear_replies
      super
    end

    def big_fs
      lines = Array.new(200) { |i| "needle #{i} #{'x' * 200}\n" }.join
      VFS::Filesystem.new('/') { file 'big.txt', content: lines }
    end

    def sent_results(script)
      script.last_request.messages.flat_map(&:tool_results).map(&:text)
    end

    def ask(tool, budget)
      script = stub_replies(tool_call('grep', pattern: 'needle'), 'done')
      Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test')
                 .with_tools(tool).with_context_budget(**budget).ask('find the needles')
      script
    end

    def test_a_spilled_grep_result_reaches_the_wire_whole_under_a_small_budget
      script = ask(Preset.grep(Preset.workspace(big_fs)), per_result: 100)
      sent = JSON.parse(sent_results(script).first)

      assert sent['spilled']
      assert_match(%r{\Aresults/grep-\h{12}\.json\z}, sent['path'])
    end

    def test_an_unspilled_result_is_cut_by_the_budget
      ws = Preset.workspace(big_fs, inline_limit: nil)
      sent = sent_results(ask(Preset.grep(ws), per_result: 500)).first

      assert_operator sent.length, :<=, 2_000
      assert_includes sent, 'left out of this tool result'
    end
  end
end
