# frozen_string_literal: true

require 'test_helper'
require 'webmock/minitest'

# The HttpClient retry loop. Nothing here sleeps; delays go to a recording
# sleeper.
class TestTransportHttp < Minitest::Test
  Transport = Cosmos::Llm::Transport
  URL = 'https://api.example.com'

  def setup
    @slept = []
    @sleeper = ->(seconds) { @slept << seconds }
  end

  def client(policy: {}, **settings)
    Cosmos::Llm::HttpClient.new(url: URL, sleeper: @sleeper, random: -> { 0.5 },
                                settings: Transport::Settings.new(retry_policy: policy, **settings))
  end

  # --- HttpClient: non-streaming ---------------------------------------

  def test_429_with_retry_after_then_200_succeeds
    stub_request(:post, "#{URL}/chat")
      .to_return({ status: 429, body: '{}', headers: { 'Retry-After' => '1', 'Content-Type' => 'application/json' } },
                 { status: 200, body: '{"ok":true}', headers: { 'Content-Type' => 'application/json' } })

    response = client.post('chat') { |req| req.body = { a: 1 } }

    assert_equal 200, response.status
    assert_equal({ 'ok' => true }, response.body)
    assert_equal [1.0], @slept
    assert_requested :post, "#{URL}/chat", times: 2
  end

  def test_server_errors_back_off_on_the_policy_curve
    stub_request(:post, "#{URL}/chat").to_return(status: 503, body: '{}').then.to_return(status: 200, body: '{}')

    client(policy: { initial_backoff_ms: 200, jitter: 'equal' }).post('chat')

    assert_equal [0.15], @slept # equal jitter at 0.5: 200 * 0.75
  end

  def test_gives_back_the_last_retryable_response
    stub_request(:post, "#{URL}/chat").to_return(status: 500, body: '{}')

    response = client.post('chat')

    assert_equal 500, response.status
    assert_requested :post, "#{URL}/chat", times: 3
    assert_equal 2, @slept.size
  end

  def test_non_retryable_status_is_sent_once
    stub_request(:post, "#{URL}/chat").to_return(status: 400, body: '{}')

    assert_equal 400, client.post('chat').status
    assert_requested :post, "#{URL}/chat", times: 1
    assert_empty @slept
  end

  def test_retry_after_beyond_the_cap_is_not_waited_for
    stub_request(:post, "#{URL}/chat").to_return(status: 429, body: '{}', headers: { 'Retry-After' => '3600' })

    assert_equal 429, client.post('chat').status
    assert_requested :post, "#{URL}/chat", times: 1
    assert_empty @slept
  end

  def test_connection_refused_becomes_connection_error_after_every_attempt
    stub_request(:post, "#{URL}/chat").to_raise(Errno::ECONNREFUSED)

    error = assert_raises(Cosmos::Llm::ConnectionError) { client(policy: { max_attempts: 4 }).post('chat') }

    assert_kind_of Cosmos::Llm::NetworkError, error
    assert_requested :post, "#{URL}/chat", times: 4
    assert_equal [1, 2, 3, 4], error.attempts.map(&:number)
    assert_equal :attempts_exhausted, error.stopped_because
    assert_match(/after 4 attempt/, error.message)
  end

  def test_transport_errors_keep_no_faraday_cause
    stub_request(:post, "#{URL}/chat").to_raise(Errno::ECONNREFUSED)

    error = assert_raises(Cosmos::Llm::ConnectionError) { client(policy: false).post('chat') }

    assert_nil error.cause
    assert_nil error.attempts.last.backoff_ms
  end

  def test_timeout_becomes_timeout_error
    stub_request(:post, "#{URL}/chat").to_timeout

    error = assert_raises(Cosmos::Llm::TimeoutError) { client(policy: false).post('chat') }

    assert_equal 1, error.attempts.size
    assert_requested :post, "#{URL}/chat", times: 1
  end

  def test_post_is_not_replayed_after_a_read_timeout
    stub_request(:post, "#{URL}/chat").to_raise(Net::ReadTimeout)

    error = assert_raises(Cosmos::Llm::TimeoutError) { client.post('chat') }

    assert_requested :post, "#{URL}/chat", times: 1
    assert_equal :sent_request_timed_out, error.stopped_because
    assert_empty @slept
  end

  def test_post_is_not_replayed_after_a_write_timeout
    stub_request(:post, "#{URL}/chat").to_raise(Net::WriteTimeout)

    assert_raises(Cosmos::Llm::TimeoutError) { client.post('chat') }
    assert_requested :post, "#{URL}/chat", times: 1
  end

  def test_post_is_retried_after_an_open_timeout
    stub_request(:post, "#{URL}/chat").to_raise(Net::OpenTimeout).then.to_return(status: 200, body: '{}')

    assert_equal 200, client.post('chat').status
    assert_requested :post, "#{URL}/chat", times: 2
  end

  def test_get_is_retried_after_a_read_timeout
    stub_request(:get, "#{URL}/models").to_raise(Net::ReadTimeout).then.to_return(status: 200, body: '{}')

    assert_equal 200, client.get('models').status
    assert_requested :get, "#{URL}/models", times: 2
  end

  def test_get_is_retried_too
    stub_request(:get, "#{URL}/models").to_return({ status: 502, body: '{}' }, { status: 200, body: '{}' })

    assert_equal 200, client.get('models').status
    assert_equal 1, @slept.size
  end

  def test_timeouts_reach_the_connection
    conn = client(timeout: 42, open_timeout: 7).instance_variable_get(:@conn)
    assert_equal [42, 7], [conn.options.timeout, conn.options.open_timeout]
  end
end

# The HttpClient retry loop with a fallback model ready (-1062).
class TestTransportFallbackReady < Minitest::Test
  Transport = Cosmos::Llm::Transport
  URL = 'https://api.example.com'

  def setup
    @slept = []
    @sleeper = ->(seconds) { @slept << seconds }
  end

  def client
    Cosmos::Llm::HttpClient.new(url: URL, sleeper: @sleeper, random: -> { 0.5 }, settings: Transport::Settings.new)
  end

  def ready(categories = %i[rate_limit server network timeout], &) = Transport.with_fallback_ready(categories, &)

  def test_a_long_retry_after_is_left_to_the_fallback
    stub_request(:post, "#{URL}/chat").to_return(status: 429, body: '{}', headers: { 'Retry-After' => '30' })

    assert_equal 429, ready { client.post('chat') }.status
    assert_requested :post, "#{URL}/chat", times: 1
    assert_empty @slept
  end

  def test_a_short_wait_is_still_retried_in_place
    stub_request(:post, "#{URL}/chat").to_return({ status: 503, body: '{}', headers: { 'Retry-After' => '1' } },
                                                 { status: 200, body: '{}' })

    assert_equal 200, ready { client.post('chat') }.status
    assert_equal [1.0], @slept
  end

  def test_a_failed_connection_is_left_to_the_fallback
    stub_request(:post, "#{URL}/chat").to_raise(Errno::ECONNREFUSED)

    error = assert_raises(Cosmos::Llm::ConnectionError) { ready { client.post('chat') } }
    assert_equal :fallback_ready, error.stopped_because
    assert_requested :post, "#{URL}/chat", times: 1
  end

  def test_categories_the_fallback_would_not_take_are_retried_as_usual
    stub_request(:post, "#{URL}/chat").to_raise(Errno::ECONNREFUSED)

    assert_raises(Cosmos::Llm::ConnectionError) { ready(%i[rate_limit]) { client.post('chat') } }
    assert_requested :post, "#{URL}/chat", times: 3
  end

  def test_policy_stops_for_a_fallback_only_past_the_wait
    policy = Transport::RetryPolicy.new(jitter: :none)

    assert_equal :fallback_ready, policy.decide(attempt: 1, retryable: true, retry_after_ms: 2001,
                                                fallback_wait_ms: 2000).stopped_because
    assert policy.decide(attempt: 1, retryable: true, retry_after_ms: 2000, fallback_wait_ms: 2000).retry?
    assert policy.decide(attempt: 1, retryable: true, fallback_wait_ms: 2000).retry?, 'a 100 ms backoff'
  end

  def test_fallback_ready_is_scoped_to_the_block
    ready { assert Transport.fallback_ready.accepts?(:server) }

    assert_nil Transport.fallback_ready
  end
end
