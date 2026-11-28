# frozen_string_literal: true

require_relative 'integration_helper'
require 'cosmos/llm/test_helper'

module PresetIntegration
  # Output contracts (lib/TODO/-1120) against a workspace's write log and a
  # Loop run of the write preset.
  class OutputContractTest < Minitest::Test
    include Helpers
    include Cosmos::Llm::TestHelper

    Tool = Cosmos::Llm::Tool

    def setup
      @ws = Preset.workspace(build_fs)
      @write = Preset.write(@ws)
      @contract = Tool::OutputContract.new(path: 'out/report.md', media_type: 'text/markdown',
                                           must_be_written_this_run: true)
    end

    def test_a_file_from_before_the_run_is_not_touched
      # An earlier run wrote the report.
      @write.call_outcome(file_path: 'out/report.md', content: '# v1')
      # This run writes something else.
      since = @ws.write_mark
      @write.call_outcome(file_path: 'notes.md', content: 'n')

      assert_equal ['notes.md'], @ws.run_writes(since: since).paths
      assert_equal :entry_not_touched, @ws.check_output_contract(@contract, since: since).status

      @write.call_outcome(file_path: 'out/report.md', content: '# v2')

      assert_predicate @ws.check_output_contract(@contract, since: since), :valid?
    end

    def test_a_missing_entry_and_a_wrong_type
      assert_equal :no_artifact, @ws.check_output_contract(@contract).status
      @write.call_outcome(file_path: 'out/report.json', content: '{}')

      assert_equal :entry_missing, @ws.check_output_contract(@contract).status
      json = Tool::OutputContract.new(path: 'out/report.json', media_type: 'text/markdown')

      assert_equal :type_mismatch, @ws.check_output_contract(json).status
      assert_equal :entry_unreadable, @ws.check_output_contract('src').status
    end

    def test_a_loop_run_that_writes_the_report_meets_its_contract
      stub_replies tool_call(:write, file_path: 'out/report.md', content: "# Q3\n"), 'Done.'
      result = Tool::Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@write], user: 'Report',
                              output_contract: @contract, output_fs: @ws)

      assert_predicate result[:verdict], :success?
      assert_equal "# Q3\n", @ws.store.read('out/report.md')
    end

    def test_a_loop_run_that_forgets_the_report_fails_its_contract
      stub_replies 'Done, I think.'
      events = []
      result = Tool::Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@write], user: 'Report',
                              output_contract: @contract, output_fs: @ws, events: events)

      assert_equal :no_artifact, result[:verdict].deliverable.status
      assert_equal 'contract.no_artifact', Tool.classify_run(events).code
    end
  end
end
