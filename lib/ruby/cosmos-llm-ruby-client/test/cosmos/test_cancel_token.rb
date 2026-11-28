# frozen_string_literal: true

require 'test_helper'
require 'ostruct'

# CancelToken: the flag, its children, waiting, and the transport's checks.
class TestCancelToken < Minitest::Test
  L = Cosmos::Llm
  Token = L::CancelToken

  def test_cancel_once
    token = Token.new

    refute_predicate token, :cancelled?
    assert token.cancel('why')
    refute token.cancel('again')
    assert_equal 'why', token.reason
    assert_raises(L::CancelledError) { token.check! }
  end

  def test_children_are_cancelled_with_their_parent
    parent = Token.new
    child = parent.child
    released = parent.child.release
    parent.cancel('down')

    assert_equal 'down', child.reason
    refute_predicate released, :cancelled?
    assert_predicate parent.child, :cancelled?, 'a child of a cancelled token starts cancelled'
  end

  def test_wait_returns_when_another_thread_cancels
    token = Token.new
    waiter = Thread.new { token.wait }
    Thread.pass until waiter.status == 'sleep'
    token.cancel

    assert waiter.value
  end

  def test_wait_with_no_time_left_returns_at_once
    refute Token.new.wait(0)
  end

  def test_current_is_fiber_local_and_scoped
    token = Token.new
    Token.with_current(token) do
      assert_same token, Token.current
      assert_nil Thread.new { Token.current }.value
    end

    assert_nil Token.current
  end

  def test_pause_uses_the_given_sleeper_and_checks_after
    token = Token.new
    slept = []
    sleeper = lambda { |s|
      slept << s
      token.cancel
    }

    assert_raises(L::CancelledError) { Token.with_current(token) { Token.pause(2.5, sleeper: sleeper) } }
    assert_equal [2.5], slept
  end

  def test_pause_without_a_sleeper_waits_on_the_token
    token = Token.new
    token.cancel

    assert_raises(L::CancelledError) { Token.with_current(token) { Token.pause(60) } }
  end

  # A connection that feeds two SSE events, the token cancelled after the first.
  class CancellingConn
    def initialize(token) = @token = token

    def post(_path)
      req = OpenStruct.new(headers: {}, options: OpenStruct.new)
      yield req
      ["data: {\"n\":1}\n\n", "data: {\"n\":2}\n\n"].each do |chunk|
        req.options.on_data.call(chunk, chunk.bytesize, OpenStruct.new(status: 200))
        @token.cancel
      end
      OpenStruct.new(status: 200, body: '', headers: {})
    end
  end

  def test_a_stream_stops_at_the_next_event_after_a_cancel
    token = Token.new
    http = L::HttpClient.new(url: 'https://api.example.com')
    http.instance_variable_set(:@conn, CancellingConn.new(token))
    seen = []
    assert_raises(L::CancelledError) do
      Token.with_current(token) { http.post_stream('chat') { |s| s.on_chunk { |c| seen << c } } }
    end

    assert_equal [{ 'n' => 1 }], seen
  end
end

# A token with +poll:+ cancels itself, and its children, when the poll
# gives a reason (how a deadline reuses CancelToken).
class TestPolledCancelToken < Minitest::Test
  L = Cosmos::Llm
  Token = L::CancelToken

  def test_a_polled_token_cancels_itself_and_its_children_at_a_check
    due = false
    token = Token.new(poll: -> { 'time is up' if due })
    child = token.child

    refute_predicate child, :cancelled?
    due = true

    assert_predicate child, :cancelled?
    assert_equal ['time is up', 'time is up'], [token.reason, child.reason]
    assert_raises(L::CancelledError) { token.check! }
  end

  def test_a_parent_cancel_wins_and_the_poll_is_not_asked_again
    asked = 0
    parent = Token.new
    token = Token.new(parent: parent, poll: -> { (asked += 1) && nil })
    parent.cancel('stop')

    assert_predicate token, :cancelled?
    assert_equal ['stop', 0], [token.reason, asked]
  end

  def test_a_wait_on_a_polled_token_returns_at_once_when_it_is_due
    assert Token.new(poll: -> { 'due' }).wait(60)
  end

  def test_a_scripted_interval_goes_through_the_transport_sleeper
    slept = []
    saved = L::Transport.custom_sleeper
    L::Transport.sleeper = ->(s) { slept << s }
    c = L::Client.new(:scripted, script: L::Scripted::Script.new('a b', interval: 0.5))
    c.stream(messages: [{ role: 'user', content: 'hi' }]) { |_chunk| nil }

    assert_equal [0.5] * 3, slept
  ensure
    L::Transport.sleeper = saved
  end
end
