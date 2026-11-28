# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # The UsageLedger IR against the Rust golden and the Rust unit tests
      # in +src/ledger.rs+.
      class TestUsageLedger < Minitest::Test
        def tokens(prompt, completion, **)
          Cosmos::Llm::Usage.new(prompt_tokens: prompt, completion_tokens: completion, **)
        end

        def two_requests
          UsageLedger.new.record('a', 1, tokens(100, 10)).record('b', 2, tokens(150, 5))
        end

        def test_the_golden_round_trips
          json = RustCrate.json(:tool, 'tests/golden/usage_ledger.json')
          ledger = UsageLedger.from_h(json)

          assert_equal json, ledger.to_h
          assert_equal %w[msg_01 2], ledger.requests.reject(&:inherited).map(&:request_id)
          assert_equal :additive, ledger.first.usage.accounting
          assert_equal Cosmos::Llm::CostStatus.unpriced(:partial), ledger.aggregate.cost_status
          assert_equal false, ledger.reconciles
          assert_equal 4, ledger.inherited_usage.completion_tokens
        end

        def test_a_matching_aggregate_reconciles
          ledger = two_requests.then { |l| l.close(l.total) }
          assert ledger.reconciles
          assert_equal 'a', ledger.first.request_id
          assert_equal [250, 2], [ledger.total.prompt_tokens, ledger.total.steps]
        end

        def test_a_sum_that_differs_from_the_aggregate_does_not_reconcile
          ledger = two_requests
          aggregate = ledger.total.with(prompt_tokens: ledger.total.prompt_tokens + 1)
          assert_equal false, ledger.close(aggregate).reconciles
        end

        def test_a_request_without_usage_makes_reconciliation_unknown
          ledger = two_requests.record(nil, 3, nil)
          assert_equal '3', ledger.requests.last.request_id
          assert_nil ledger.close(ledger.total).reconciles
          assert_nil two_requests.reconcile
        end

        def test_inherited_usage_is_shown_but_not_in_the_owners_total
          child = UsageLedger.new.record(nil, 1, tokens(40, 4))
          parent = two_requests.inherit('task_1/', child)

          assert_equal [250, 40, 290],
                       [parent.total.prompt_tokens, parent.inherited_usage.prompt_tokens,
                        parent.total_with_inherited.prompt_tokens]
          assert parent.requests.last.inherited
          assert_equal 'task_1/1', parent.requests.last.request_id
          assert parent.close(two_requests.total).reconciles
        end

        def test_an_unpriced_request_makes_the_total_partial
          ledger = UsageLedger.new.record(nil, 1, tokens(1, 1, cost: 0.1)).record(nil, 2, tokens(1, 1))
          assert_in_delta 0.1, ledger.total.cost
          assert_equal Cosmos::Llm::CostStatus.unpriced(:partial), ledger.total.cost_status
        end

        def test_append_clears_the_aggregate
          ledger = two_requests.then { |l| l.close(l.total) }.append(two_requests)
          assert_equal 4, ledger.requests.size
          assert_nil ledger.aggregate
          assert_nil ledger.reconciles
        end

        def test_the_same_cached_prompt_gives_the_same_uncached_input
          openai = Cosmos::Llm::Usage.coerce('prompt_tokens' => 1000, 'completion_tokens' => 10,
                                             'prompt_tokens_details' => { 'cached_tokens' => 800 })
          anthropic = Cosmos::Llm::Usage.coerce('input_tokens' => 200, 'output_tokens' => 10,
                                                'cache_read_input_tokens' => 800)
          assert_equal([200, 200], [openai, anthropic].map { |u| TokenUsage.from_usage(u).uncached_input })
        end
      end

      # The ledger Loop.run returns.
      class TestLoopLedger < Minitest::Test
        include Cosmos::Llm::TestHelper

        def read_tool
          Definition.new(:read) do
            parameter :path, type: :string, required: true
            execute { |_params| 'fn main() {}' }
          end
        end

        def client = Cosmos::Llm.new(:openai, model: 'gpt-4o', max_retries: 0)

        def test_each_request_is_recorded_and_the_ledger_reconciles
          stub_replies reply(tool_call(:read, path: 'a'), usage: usage(prompt_tokens: 100, completion_tokens: 5)),
                       reply('Done.', usage: usage(prompt_tokens: 120, completion_tokens: 3, cache_read_tokens: 100))
          result = Loop.run(client: client, tools: [read_tool], user: 'look')
          ledger = result[:ledger]

          assert_equal([%w[1 1], %w[2 2]], ledger.requests.map { |e| [e.request_id, e.turn.to_s] })
          assert_equal 100, ledger.first.usage.prompt_tokens
          assert_equal result[:usage].prompt_tokens, ledger.total.prompt_tokens
          assert_equal 2, ledger.aggregate.steps
          assert ledger.reconciles
        end

        def test_a_retried_run_keeps_every_request
          stub_replies reply(tool_call(:read, path: 'a'), usage: usage(prompt_tokens: 10, completion_tokens: 1)),
                       error(ServerError, 'unavailable', status: 503),
                       reply('Done.', usage: usage(prompt_tokens: 20, completion_tokens: 1))
          result = Loop.run(client: client, tools: [read_tool], user: 'look',
                            run_retry: RunRetry.new(sleeper: ->(_) {}, random: -> { 0.0 }))

          assert_equal [1, 1], result[:ledger].requests.map(&:turn)
          assert result[:ledger].reconciles
          assert_equal 30, result[:ledger].total.prompt_tokens
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
