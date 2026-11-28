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
