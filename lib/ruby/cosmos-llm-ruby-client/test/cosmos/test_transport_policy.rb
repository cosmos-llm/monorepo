# frozen_string_literal: true

require 'test_helper'
require 'json'

# The transport IRs (RetryPolicy, Settings) and Retry-After parsing.
class TestTransportPolicy < Minitest::Test
  Transport = Cosmos::Llm::Transport
  GOLDEN = File.expand_path('../golden/transport', __dir__)

  # --- RetryPolicy ------------------------------------------------------

  def test_defaults_match_the_rust_policy
    policy = Transport::RetryPolicy.new
    assert_equal({ max_attempts: 3, initial_backoff_ms: 100, max_backoff_ms: 30_000, multiplier: 2.0,
                   jitter: 'full', max_retry_after_ms: 60_000 }, policy.to_h)
    assert_equal 1, Transport::RetryPolicy.none.max_attempts
  end

  def test_policy_round_trips_the_golden
    json = JSON.parse(File.read(File.join(GOLDEN, 'retry_policy.json')))
    policy = Transport::RetryPolicy.from_h(json)
    assert_equal 'equal', policy.jitter
    assert_equal json, JSON.parse(JSON.generate(policy.to_h))
  end

  def test_backoff_grows_then_clamps
    policy = Transport::RetryPolicy.new(initial_backoff_ms: 1000, max_backoff_ms: 4000, jitter: :none)
    assert_equal([1000, 1000, 2000, 4000, 4000], [0, 1, 2, 3, 50].map { |n| policy.backoff_ms(n) })
    assert_equal 4000, policy.backoff_ms(100_000)
  end

  def test_policy_clamps_its_inputs
    policy = Transport::RetryPolicy.new(max_attempts: 0, multiplier: 0.5)
    assert_equal 1, policy.max_attempts
    assert_in_delta 1.0, policy.multiplier
    assert_raises(ArgumentError) { Transport::RetryPolicy.new(jitter: 'sometimes') }
  end

  def test_decide_stops_in_rust_order
    policy = Transport::RetryPolicy.new(max_attempts: 3)
    assert_equal :not_retryable, policy.decide(attempt: 1, retryable: false).stopped_because
    assert_equal :attempts_exhausted, policy.decide(attempt: 3, retryable: true).stopped_because
    assert_equal :delay_too_long, policy.decide(attempt: 1, retryable: true, retry_after_ms: 61_000).stopped_because
  end

  def test_decide_prefers_the_server_delay
    policy = Transport::RetryPolicy.new(max_attempts: 3, initial_backoff_ms: 1000, jitter: 'none')
    honored = policy.decide(attempt: 1, retryable: true, retry_after_ms: 1500)
    assert honored.retry?
    assert_equal [1500, true], [honored.delay_ms, honored.honored_retry_after]
    assert_equal 2000, policy.decide(attempt: 2, retryable: true).delay_ms
  end

  def test_jitter_modes
    full = Transport::RetryPolicy.new(initial_backoff_ms: 4000)
    equal = full.with(jitter: 'equal')
    assert_equal 0, full.decide(attempt: 1, retryable: true, random: 0.0).delay_ms
    assert_equal 2000, full.decide(attempt: 1, retryable: true, random: 0.5).delay_ms
    assert_equal 2000, equal.decide(attempt: 1, retryable: true, random: 0.0).delay_ms
    assert_equal 0, full.decide(attempt: 1, retryable: true, random: Float::NAN).delay_ms
  end

  def test_coerce
    assert_equal Transport::RetryPolicy.new, Transport::RetryPolicy.coerce(nil)
    assert_equal 1, Transport::RetryPolicy.coerce(false).max_attempts
    assert_equal 5, Transport::RetryPolicy.coerce('max_attempts' => 5).max_attempts
  end

  # --- Settings ---------------------------------------------------------

  def test_settings_round_trip_the_golden
    json = JSON.parse(File.read(File.join(GOLDEN, 'settings.json')))
    settings = Transport::Settings.from_h(json)
    assert_equal 30, settings.stream_read_timeout
    assert_equal json, JSON.parse(JSON.generate(settings.to_h))
  end

  def test_merge_applies_the_shortcut_options
    settings = Transport::Settings.new.merge(timeout: 60, max_retries: 5, retry_base: 0.5, retry_max: 4)
    assert_equal [60, 60], [settings.timeout, settings.stream_read_timeout]
    fields = settings.retry_policy.to_h.values_at(:max_attempts, :initial_backoff_ms, :max_backoff_ms)
    assert_equal [6, 500, 4000], fields
  end

  def test_merge_takes_a_whole_policy_and_rejects_unknown_keys
    assert_equal 1, Transport::Settings.new.merge(retry_policy: false).retry_policy.max_attempts
    assert_raises(ArgumentError) { Transport::Settings.new.merge(retries: 2) }
  end

  # --- Retry-After ------------------------------------------------------

  NOW = Time.utc(2026, 1, 1, 12, 0, 0)

  def after(headers) = Transport.retry_after_ms(headers, now: NOW)

  def test_retry_after_in_seconds_or_milliseconds
    assert_equal 1000, after('Retry-After' => '1')
    assert_equal 250, after('retry-after-ms' => '250', 'Retry-After' => '1')
    assert_equal 3000, after('RateLimit-Reset' => '3')
  end

  def test_retry_after_as_an_http_date
    assert_equal 5000, after('Retry-After' => (NOW + 5).httpdate)
    assert_equal 0, after('Retry-After' => (NOW - 5).httpdate)
  end

  def test_unreadable_retry_after_is_ignored
    assert_nil after('Retry-After' => 'soon')
    assert_nil after(nil)
  end
end
