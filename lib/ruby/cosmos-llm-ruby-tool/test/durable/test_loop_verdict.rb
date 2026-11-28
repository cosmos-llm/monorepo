# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # The run verdict (lib/TODO/-1120) on Loop runs, ported from the Rust
      # agent tests.
      class TestLoopVerdict < Minitest::Test
        include Cosmos::Llm::TestHelper

        Protocol = Cosmos::Llm::Integrity::MarkerProtocol

        def setup
          @files = {}
          files = @files
          @write = Definition.new(:write) do
            description 'Writes a file'
            parameter :file_path, type: :string, required: true
            effect :mutating
            execute do |params|
              files[params[:file_path]] = '# report'
              'wrote'
            end
          end
        end

        def run_loop(stream: false, **)
          events = []
          result = Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@write], user: 'hi',
                            max_steps: 4, stream: stream, events: events, **)
          [result, events]
        end

        def test_a_length_stop_is_truncated_even_when_the_text_looks_complete
          stub_replies reply('All done. Everything works.', finish_reason: 'max_tokens')
          result, events = run_loop

          assert_equal [:finished, 'max_tokens'], [result[:reason], result[:finish_reason]]
          assert_equal Completion.new(type: :truncated, finish_reason: 'max_tokens'), result[:verdict].completion
          assert_equal({ 'type' => 'run_verdict', 'verdict' => result[:verdict].to_h }, events[-2])
          assert_equal 'timeline', events.last['type']
        end

        def test_the_done_marker_is_requested_stripped_and_authenticated
          [false, true].each do |stream|
            script = stub_replies("Fixed.\n<cosmos-done key=\"n1\"/>\nSummary: one bug.")
            result, events = run_loop(stream: stream, system: 'Be brief.', done_marker: Protocol.done.with_nonce('n1'))

            assert_marker_run(script, result, events)
            clear_replies
          end
        end

        def assert_marker_run(script, result, events)
          system = script.requests.first.messages.first

          assert_equal :system, system.role
          assert system.text.start_with?('Be brief.')
          assert_includes system.text, '<cosmos-done key="n1"/>'
          assert_equal "Fixed.\n\nSummary: one bug.", result[:text]
          assert_equal :done_authenticated, result[:verdict].completion.type
          assert(events.any? { |e| e['type'] == 'marker' && e['marker']['authenticated'] })
          refute(result[:messages].drop(1).any? { |m| m.text.to_s.include?('n1') })
        end

        def test_a_marker_with_a_stale_key_or_in_a_fence_is_no_signal
          ['Done.<cosmos-done key="old"/> Bye.',
           "Like this:\n```\n<cosmos-done key=\"n1\"/>\n```\nBye."].each do |text|
            stub_replies(text)
            result, = run_loop(done_marker: Protocol.done.with_nonce('n1'))

            assert_equal Completion.new(type: :no_signal, stop: :finished), result[:verdict].completion, text
            clear_replies
          end
        end

        def test_an_output_contract_needs_a_write_this_run
          @files['report.md'] = 'stale'
          contract = OutputContract.new(path: 'report.md', media_type: 'text/markdown', must_be_written_this_run: true)
          stub_replies 'Done.'
          result, events = run_loop(output_contract: contract, output_fs: @files)

          assert_equal :entry_not_touched, result[:verdict].deliverable.status
          failure = Tool.classify_run(events)

          assert_equal [:output_contract, 'contract.entry_not_touched', :client_product, false],
                       [failure.category, failure.code, failure.domain, failure.retryable]
        end

        def test_a_write_this_run_meets_the_contract
          @files['report.md'] = 'stale'
          contract = OutputContract.new(path: 'report.md', media_type: 'text/markdown', must_be_written_this_run: true)
          stub_replies tool_call(:write, file_path: 'report.md'), 'Done.'
          run = Loop.start(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [@write], user: 'hi',
                           output_contract: contract, output_fs: @files)
          result = run.complete

          assert_predicate result[:verdict].deliverable, :valid?
          assert_predicate result[:verdict], :success?
          assert_equal ['report.md'], run.writes.paths
        end

        def test_a_contract_needs_a_filesystem
          assert_raises(ArgumentError) { run_loop(output_contract: 'report.md') }
        end

        def test_a_run_that_stops_early_is_not_succeeded
          stub_replies tool_call(:write, file_path: 'report.md'), 'never'
          result, = run_loop(output_contract: 'report.md', output_fs: @files, budget: ->(_usage) { false })

          assert_equal :budget, result[:reason]
          assert_equal Completion.new(type: :no_signal, stop: :budget), result[:verdict].completion
          assert_equal :not_succeeded, result[:verdict].deliverable.status
        end
      end
    end
  end
end
