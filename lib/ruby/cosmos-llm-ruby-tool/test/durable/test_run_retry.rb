# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'
require 'cosmos/llm/protocols/anthropic_messages'
require 'cosmos/llm/protocols/chat_completions'

module Cosmos
  module Llm
    module Tool
      # The run-retry IRs against the Rust goldens, and RunRetry.decide
      # against the Rust unit tests in +src/run_retry.rs+.
      class TestRunRetryDecide < Minitest::Test
        def golden(name) = RustCrate.json(:tool, "tests/golden/#{name}.json")

        def test_run_retry_policy_golden_round_trips
          json = golden('run_retry_policy')
          policy = RunRetryPolicy.from_h(json)
          assert_equal RunRetryPolicy.new(max_retries: 2, resume: false, replay_idempotent_tools: true, billable: true),
                       policy
          assert_equal json, policy.to_h
          assert_equal RunRetryPolicy.new, RunRetryPolicy.from_h({})
        end

        def test_retry_decision_golden_round_trips
          json = golden('retry_decision')
          decisions = json.map { |h| RetryDecision.from_h(h) }
          assert_equal [RetryDecision.retry(250), RetryDecision.resume(20_000),
                        RetryDecision.stop(:billable_network_rejection)], decisions
          assert_equal json, decisions.map(&:to_h)
          assert_equal CONTINUATION_MESSAGE, json[1]['message']
        end

        def test_side_effects_golden_round_trips
          json = golden('side_effects')
          fx = SideEffects.from_h(json)
          assert_equal SideEffects.new(visible_output: 2, tool_calls: 1, non_idempotent_calls: 1, writes: 1), fx
          assert_equal json, fx.to_h
        end

        def test_retry_decided_event_matches_the_agent_event_golden
          event = golden('agent_event').find { |e| e['type'] == 'retry_decided' }
          assert_equal :user_visible_output_seen, RetryDecision.from_h(event['decision']).reason
          assert_equal event['decision'], RetryDecision.from_h(event['decision']).to_h
        end

        def test_unknown_names_are_refused
          assert_raises(ArgumentError) { RetryDecision.stop(:bored) }
          assert_raises(ArgumentError) { RetryDecision.from_h('type' => 'later') }
        end

        # -- decide, as the Rust unit tests --

        def timeout = TimeoutError.new('request timed out')

        def server(status) = Cosmos::Llm::Scripted.error(ServerError, 'unavailable', status: status).build

        def rate_limit(after = nil) = Cosmos::Llm::Scripted.error(RateLimitError, 'slow down', retry_after: after).build

        def decide(events, error, attempt = 1, policy: RunRetryPolicy.new, specs: [])
          RunRetry.decide(Tool.classify_run(events, error), attempt, SideEffects.from_events(events, specs), policy,
                          0.0)
        end

        def start = [{ 'type' => 'turn_started', 'turn' => 1 }]

        def ran(call_id, name, failed: false)
          [{ 'type' => 'tool_call_ready', 'call_id' => call_id, 'name' => name, 'input' => {} },
           { 'type' => 'tool_started', 'call_id' => call_id },
           { 'type' => 'tool_finished', 'call_id' => call_id,
             'result' => { 'content' => [{ 'type' => 'text', 'text' => failed ? 'boom' : 'ok' }],
                           'is_error' => failed } }]
        end

        def tool_turn(calls)
          [*start, *calls, { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'tool_use' } },
           { 'type' => 'turn_started', 'turn' => 2 }]
        end

        def stop(reason) = RetryDecision.stop(reason)

        def spec(name, **traits) = Spec.new(name: name, **traits)

        def test_a_timeout_before_the_first_token_retries
          assert_equal RetryDecision.retry(250), decide(start, timeout)
        end

        def test_visible_output_stops_a_retry
          events = [*start, { 'type' => 'text_delta', 'text' => 'Sure' }]
          assert_equal stop(:unsafe_failure_stage), decide(events, timeout)
          assert_equal stop(:user_visible_output_seen), decide(events, server(503))
        end

        def test_a_transient_error_after_a_tool_result_resumes
          events = tool_turn(ran('c1', 'edit'))
          assert_equal RetryDecision.resume(250), decide(events, server(503))
          assert_predicate decide(events, timeout), :resume?
        end

        def test_resume_off_falls_back_to_the_tool_call_rule
          assert_equal stop(:tool_call_seen),
                       decide(tool_turn(ran('c1', 'read')), server(503), policy: RunRetryPolicy.new(resume: false))
        end

        def test_idempotent_tools_may_be_replayed_when_asked
          read = spec(:read, idempotent: true)
          policy = RunRetryPolicy.new(resume: false, replay_idempotent_tools: true)
          assert_predicate decide(tool_turn(ran('c1', 'read')), server(503), policy: policy, specs: [read]), :retry?

          # A failed non-idempotent call blocks the retry, but not a resume.
          events = tool_turn(ran('c1', 'read'))
          events.insert(1, *ran('c2', 'post', failed: true))
          assert_equal stop(:tool_call_seen), decide(events, server(503), policy: policy, specs: [read])
          assert_predicate decide(events, server(503), policy: policy.with(resume: true), specs: [read]), :resume?
        end

        def test_an_idempotent_write_still_blocks_a_replay
          write = spec(:write, idempotent: true, effect: :mutating)
          policy = RunRetryPolicy.new(resume: false, replay_idempotent_tools: true)
          assert_equal stop(:artifact_write_seen),
                       decide(tool_turn(ran('c1', 'write')), server(503), policy: policy, specs: [write])
        end

        def test_the_default_limit_is_one_recovery
          assert_equal stop(:attempt_limit_reached), decide(start, timeout, 2)
          assert_predicate decide(start, timeout, 3, policy: RunRetryPolicy.new(max_retries: 3)), :retry?
        end

        def test_rules_apply_in_order
          assert_equal stop(:not_failed), RunRetry.decide(nil, 1, SideEffects.new, RunRetryPolicy.new)
          assert_equal stop(:cancel_requested), decide(start, CancelledError.new('stop'))
          assert_equal stop(:hard_quota), decide(start, InsufficientQuotaError.new('add credits'))
          assert_equal stop(:non_retryable_category), decide(start, AuthenticationError.new('bad key'))
          assert_equal stop(:non_retryable_category), decide(start, server(400))
          assert_equal stop(:non_retryable_category), decide(start, StreamingError.new('bad frame'))

          blank = Tool.classify_run(start)
          assert_equal :none, blank.evidence_level
          assert_equal stop(:missing_failure_signal), RunRetry.decide(blank, 1, SideEffects.new, RunRetryPolicy.new)
        end

        def test_a_rate_limit_needs_a_real_status_four_twenty_nine
          assert_equal RetryDecision.retry(500), decide(start, rate_limit)
          failure = Tool.classify_run(start, rate_limit)
          failure = failure.with(evidence: failure.evidence.with(error_variant: 'api'), evidence_level: :text_pattern)
          assert_equal stop(:non_retryable_category), RunRetry.decide(failure, 1, SideEffects.new, RunRetryPolicy.new)
        end

        def test_retry_after_is_obeyed_up_to_the_cap
          assert_equal RetryDecision.retry(20_000), decide(start, rate_limit(20))
          assert_equal stop(:retry_after_too_long), decide(start, rate_limit(61))
        end

        def test_backoff_is_equal_jitter_doubling_to_eight_seconds
          p = RunRetryPolicy.new
          assert_equal [500, 1_000, 2_000, 500, 1_500, 8_000, 4_000],
                       [p.backoff_ms(:rate_limit, 1, 0.0), p.backoff_ms(:rate_limit, 1, 1.0),
                        p.backoff_ms(:rate_limit, 2, 1.0), p.backoff_ms(:server, 1, 1.0),
                        p.backoff_ms(:server, 3, 0.5), p.backoff_ms(:server, 10, 1.0), p.backoff_ms(:server, 10, 0.0)]
        end

        def test_billable_requests_follow_the_paid_rule
          paid = RunRetryPolicy.new(billable: true, max_retries: 3)
          network = ConnectionError.new('connection refused')
          assert_predicate decide(start, network), :retry?
          assert_equal stop(:billable_network_rejection), decide(start, network, policy: paid)
          assert_equal stop(:billable_network_rejection), decide(start, timeout, policy: paid)
          assert_equal stop(:billable_status_not_retryable), decide(start, server(500), policy: paid)
          assert_predicate decide(start, server(503), policy: paid), :retry?
          assert_equal RetryDecision.retry(30_000), decide(start, rate_limit(30), policy: paid)
          assert_equal stop(:retry_after_too_long), decide(start, rate_limit(90), policy: paid)
          assert_equal stop(:attempt_limit_reached), decide(start, server(503), 2, policy: paid)
        end

        def test_a_billable_tool_submit_switches_on_the_paid_rule
          image = spec(:image, billable: true)
          events = tool_turn(ran('c1', 'image'))
          assert_equal 1, SideEffects.from_events(events, [image]).billable_submits
          assert_equal stop(:billable_network_rejection), decide(events, timeout, specs: [image])
        end

        def test_side_effects_count_what_ran
          write = spec(:write, effect: :mutating)
          events = [*start, { 'type' => 'text_delta', 'text' => '' }, { 'type' => 'thinking_delta', 'text' => 'hm' },
                    { 'type' => 'tool_call_ready', 'call_id' => 'd', 'name' => 'write', 'input' => {} },
                    { 'type' => 'tool_finished', 'call_id' => 'd',
                      'result' => { 'content' => [], 'is_error' => true } },
                    *ran('w1', 'write'), *ran('w2', 'write', failed: true), *ran('u', 'unknown')]
          assert_equal SideEffects.new(visible_output: 1, tool_calls: 3, non_idempotent_calls: 3, writes: 1),
                       SideEffects.from_events(events, [write])
        end
      end

      # RunRetry driven through Loop.run on scripted replies.
      class TestRunRetryLoop < Minitest::Test
        include Cosmos::Llm::TestHelper

        def setup
          @calls = Hash.new(0)
          @slept = []
          @events = []
          @seen = []
        end

        # A client whose transport does not retry, so every failure reaches
        # the run.
        def client(**) = Cosmos::Llm.new(:openai, model: 'gpt-4o', max_retries: 0, **)

        def tool(name, paid: false)
          calls = @calls
          Definition.new(name) do
            billable if paid
            parameter :path, type: :string, required: true
            execute { |_params| (calls[name] += 1) && 'fn main() {}' }
          end
        end

        def retrier(policy = RunRetryPolicy.new, sleeper: ->(s) { @slept << s })
          RunRetry.new(policy, sleeper: sleeper, random: -> { 0.0 })
        end

        def run_loop(tools: [tool(:read)], run_retry: retrier, client: self.client, **)
          Loop.run(client: client, tools: tools, user: 'look', events: @events, run_retry: run_retry,
                   on_event: ->(kind, payload) { @seen << payload if kind == :retry_decided }, **)
        end

        def decisions = @events.select { |e| e['type'] == 'retry_decided' }.map { |e| [e['attempt'], e['decision']] }

        def read_call = reply(tool_call(:read, path: 'src/lib.rs'))

        def test_a_timeout_before_the_first_token_retries_from_scratch
          script = stub_replies error(TimeoutError, 'request timed out'), 'Done.'
          result = run_loop

          assert_equal 'Done.', result[:text]
          assert_equal [[1, { 'type' => 'retry', 'delay_ms' => 250 }]], decisions
          assert_equal [0.25], @slept
          first, second = script.requests
          assert_equal first.messages, second.messages
          assert_equal 2, result[:messages].size
          assert_equal 2, result[:steps_taken]
          assert_equal RetryDecision.retry(250), @seen.first[:decision]
        end

        def test_a_failure_after_visible_output_stops
          stub_replies error(ServerError, 'unavailable', status: 503, after: 'Sure, '), 'unused'
          assert_raises(ServerError) { run_loop(stream: true) }

          assert_equal [[1, { 'type' => 'stop', 'reason' => 'user_visible_output_seen' }]], decisions
          assert_empty @slept
        ensure
          clear_replies
        end

        def test_a_transient_error_after_a_tool_result_resumes_without_repeating_it
          script = stub_replies read_call, error(ServerError, 'unavailable', status: 503), 'Done.'
          result = run_loop

          assert_equal 'Done.', result[:text]
          assert_equal 1, @calls[:read]
          assert_equal [[1, RetryDecision.resume(250).to_h]], decisions
          messages = script.last_request.messages
          assert_equal %i[user assistant tool user], messages.map(&:role)
          assert_equal CONTINUATION_MESSAGE, messages.last.text
          Cosmos::Llm::History.validate!(messages)
          # Each provider's lowering takes it: the results right after the
          # call, then the continuation as a user turn.
          anthropic = Cosmos::Llm::Protocols::AnthropicMessages.new.render_chat(script.last_request,
                                                                                provider: 'anthropic')
          assert_equal(%w[user assistant user], anthropic['messages'].map { |m| m['role'] })
          openai = Cosmos::Llm::Protocols::ChatCompletions.new.render_chat(script.last_request, provider: 'openai')
          assert_equal(%w[user assistant tool user], openai['messages'].map { |m| m['role'] })
          # Turns count from 1 again in the resumed attempt.
          assert_equal([1, 2, 1], @events.select { |e| e['type'] == 'turn_started' }.map { |e| e['turn'] })
        end

        def test_a_billable_submit_that_failed_at_the_network_level_stops
          stub_replies reply(tool_call(:image, path: 'cat.png')), error(ConnectionError, 'connection reset'), 'unused'
          assert_raises(ConnectionError) { run_loop(tools: [tool(:image, paid: true)]) }

          assert_equal 1, @calls[:image]
          assert_equal [[1, { 'type' => 'stop', 'reason' => 'billable_network_rejection' }]], decisions
        ensure
          clear_replies
        end

        def test_the_same_network_failure_resumes_without_a_billable_tool
          stub_replies reply(tool_call(:image, path: 'cat.png')), error(ConnectionError, 'connection reset'), 'Done.'
          assert_equal 'Done.', run_loop(tools: [tool(:image)])[:text]
          assert_equal 1, @calls[:image]
          assert_equal 'resume', decisions.first[1]['type']
        end

        def test_cancelling_during_the_wait_ends_with_the_original_error
          token = Cosmos::Llm::CancelToken.new
          stub_replies error(TimeoutError, 'request timed out'), 'unused'
          cancelling = retrier(sleeper: ->(_) { token.cancel })
          error = assert_raises(TimeoutError) { run_loop(run_retry: cancelling, cancel: token) }

          assert_equal 'request timed out', error.message
          assert_equal 'retry', decisions.first[1]['type']
        ensure
          clear_replies
        end

        def test_the_attempt_limit_stops_a_second_failure
          stub_replies error(TimeoutError, 'first'), error(TimeoutError, 'second')
          error = assert_raises(TimeoutError) { run_loop }

          assert_equal 'second', error.message
          assert_equal [[1, { 'type' => 'retry', 'delay_ms' => 250 }],
                        [2, { 'type' => 'stop', 'reason' => 'attempt_limit_reached' }]], decisions
        end

        def test_a_failure_the_transport_already_retried_is_not_retried_again
          script = stub_replies(*Array.new(3) { error(ServerError, 'unavailable', status: 503) }, 'unused')
          assert_raises(ServerError) { run_loop(client: Cosmos::Llm.new(:openai, model: 'gpt-4o')) }

          assert_equal 3, script.requests.size
          assert_equal [[1, { 'type' => 'stop', 'reason' => 'attempt_limit_reached' }]], decisions
        ensure
          clear_replies
        end

        def test_a_timeout_the_transport_will_not_replay_is_retried_by_the_run
          stub_replies error(TimeoutError, 'request timed out'), 'Done.'
          assert_equal 'Done.', run_loop(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'))[:text]
        end

        def test_a_retry_undoes_the_failed_attempt
          # The call is denied, so nothing ran; the next request fails.
          stub_replies read_call, error(ServerError, 'unavailable', status: 503), 'Done.'
          result = run_loop(approver: ->(_request) { Decision.deny('not now') }, tools: [approval_tool])

          assert_equal 0, @calls[:read]
          assert_equal 'retry', decisions.first[1]['type']
          assert_equal %i[user assistant], result[:messages].map(&:role)
          assert_equal 'Done.', result[:text]
        end

        def test_without_run_retry_the_error_is_raised
          stub_replies error(TimeoutError, 'request timed out'), 'unused'
          assert_raises(TimeoutError) { run_loop(run_retry: nil) }
          assert_empty decisions
        ensure
          clear_replies
        end

        def approval_tool
          calls = @calls
          Definition.new(:read) do
            requires_approval
            parameter :path, type: :string, required: true
            execute { |_params| (calls[:read] += 1) && 'x' }
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
