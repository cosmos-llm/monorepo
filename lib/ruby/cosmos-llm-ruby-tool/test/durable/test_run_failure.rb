# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # Runs the Rust crate's shared classify_run fixture and the run_failure
      # golden file, so both classifiers give the same verdicts.
      class TestRunFailureFixtures < Minitest::Test
        # Fixture variant → how this gem raises it. The fixture's message is
        # the variant's text; a server error carries its status the way the
        # client formats it.
        ERRORS = {
          'api' => APIError, 'rate_limit' => RateLimitError, 'authentication' => AuthenticationError,
          'invalid_request' => InvalidRequestError, 'resource_not_found' => ResourceNotFoundError,
          'timeout' => TimeoutError, 'server' => ServerError, 'configuration' => ConfigurationError,
          'model_not_found' => ModelNotFoundError, 'insufficient_quota' => InsufficientQuotaError,
          'invalid_response' => InvalidResponseError, 'streaming' => StreamingError
        }.freeze

        def error(spec)
          return nil unless spec

          message = spec['message']
          message = "#{spec['status']} Error: #{message}" if spec['status']
          ERRORS.fetch(spec['variant']).new(message)
        end

        def test_cases_classify_as_expected
          fixture = RustCrate.json(:tool, 'tests/fixtures/run_failure.json')
          assert_equal 1, fixture['v']
          wrong = fixture['cases'].filter_map do |c|
            got = Tool.classify_run(c['events'], error(c['error'])).to_h
            got.delete('detail')
            "#{c['name']}:\n  got      #{got}\n  expected #{c['expect']}" unless got == c['expect']
          end
          assert_empty wrong, wrong.join("\n")
        end

        def test_run_failure_golden_round_trips
          json = RustCrate.json(:tool, 'tests/golden/run_failure.json')
          verdict = RunFailure.from_h(json)
          assert_equal :post_tool_resume, verdict.stage
          assert_equal 2, verdict.evidence.attempt
          assert_equal json, verdict.to_h
        end

        def test_classifier_version_matches_the_golden
          assert_equal RustCrate.json(:tool, 'tests/golden/run_failure.json')['classifier_version'],
                       RunFailures.classifier_version
        end

        def test_symbol_keys_and_types_work_too
          events = [{ type: :turn_started, turn: 1 }, { type: :text_delta, text: 'Hel' }]
          verdict = Tool.classify_run(events, TimeoutError.new('timed out'))
          assert_equal :mid_stream, verdict.stage
          assert_equal :stream_idle_timeout, verdict.mechanism
        end
      end

      # The events Loop.run records feed classify_run.
      class TestLoopEvents < Minitest::Test
        include Cosmos::Llm::TestHelper

        def client = Cosmos::Llm.new(:openai, model: 'gpt-4o')

        def read_tool
          Definition.new(:read) do
            effect :read_only
            parameter :path, type: :string, required: true
            execute { |_params| 'fn main() {}' }
          end
        end

        def read_call
          reply('Reading it.', tool_call(:read, path: 'src/lib.rs'))
        end

        def test_a_timeout_after_a_tool_result_is_post_tool_resume
          events = []
          stub_replies read_call, error(TimeoutError, 'request timed out')
          error = assert_raises(TimeoutError) do
            Loop.run(client: client, tools: [read_tool], user: 'look', events: events)
          end

          assert_equal(%w[turn_started text_delta tool_call_started tool_call_ready tool_started tool_finished
                          turn_finished turn_started error timeline],
                       events.map { |e| e['type'] })
          verdict = Tool.classify_run(events, error)
          assert_equal :timeout, verdict.category
          assert_equal :post_tool_resume, verdict.stage
          assert_equal :post_tool_resume_timeout, verdict.mechanism
          assert_equal 2, verdict.evidence.turn
        end

        def test_a_loop_halt_classifies_as_limit_reached
          failing = Definition.new(:run) do
            parameter :command, type: :string, required: true
            execute { |_params| raise 'tests failed' }
          end
          stub_replies(*Array.new(8) { tool_call(:run, command: 'cargo test') })
          events = []
          result = Loop.run(client: client, tools: [failing], user: 'fix', max_steps: 20,
                            loop_guard: :halt, events: events)

          assert_equal :loop_detected, result[:reason]
          assert_includes events.map { |e| e['type'] }, 'loop_halted'
          verdict = Tool.classify_run(events)
          assert_equal :limit_reached, verdict.category
          assert_equal 'stop.loop_detected', verdict.code
        end

        def test_events_parse_as_the_rust_agent_event_shape
          events = []
          stub_replies read_call, 'done'
          Loop.run(client: client, tools: [read_tool], user: 'look', events: events)
          finished = events.find { |e| e['type'] == 'tool_finished' }
          assert_equal({ 'content' => [{ 'type' => 'text', 'text' => 'fn main() {}' }], 'is_error' => false },
                       finished['result'])
          # The run closes with its verdict, then its timeline, as in Rust.
          assert_equal({ 'type' => 'turn_finished', 'turn' => 2, 'stop' => { 'type' => 'end_turn' } }, events[-3])
          assert_equal({ 'type' => 'run_verdict', 'verdict' => { 'completion' => { 'type' => 'done' } } }, events[-2])
          assert_equal 'timeline', events.last['type']
          assert_equal(%w[turn_started text_delta tool_call_started tool_call_ready tool_started
                          tool_finished turn_finished turn_started text_delta turn_finished run_verdict timeline],
                       events.map { |e| e['type'] })
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
