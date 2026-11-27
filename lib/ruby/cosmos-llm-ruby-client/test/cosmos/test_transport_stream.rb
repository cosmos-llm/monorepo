# frozen_string_literal: true

require 'test_helper'
require 'ostruct'
require 'webmock/minitest'

# Streams under the retry loop: replayed only until response bytes arrive.
# Nothing here sleeps.
class TestTransportStream < Minitest::Test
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

  # --- HttpClient: streaming -------------------------------------------

  # A connection whose +post+ feeds +chunks+ to +on_data+ with a 200 status
  # and then raises +error+ (if any), recording every request.
  class FakeConn
    attr_reader :requests

    def initialize(*scripts)
      @scripts = scripts
      @requests = []
    end

    def post(_path)
      req = OpenStruct.new(headers: {}, options: OpenStruct.new)
      yield req
      @requests << req
      chunks, error = @scripts.shift
      chunks.each { |c| req.options.on_data.call(c, c.bytesize, OpenStruct.new(status: 200)) }
      raise error if error

      OpenStruct.new(status: 200, body: '', headers: {})
    end
  end

  def stream_with(conn, settings = {})
    http = client(**settings)
    http.instance_variable_set(:@conn, conn)
    chunks = []
    response = http.post_stream('chat') { |s| s.on_chunk { |c| chunks << c } }
    [response, chunks]
  end

  def test_stream_that_fails_after_a_chunk_is_not_replayed
    conn = FakeConn.new([["data: {\"n\":1}\n\n"], Faraday::ConnectionFailed.new('reset by peer')])

    error = assert_raises(Cosmos::Llm::ConnectionError) { stream_with(conn) }

    assert_equal 1, conn.requests.size
    assert_equal :stream_started, error.stopped_because
    assert_empty @slept
  end

  def test_stream_that_fails_before_any_bytes_is_retried
    conn = FakeConn.new([[], Faraday::ConnectionFailed.new('refused')], [["data: {\"n\":1}\n\n", "data: [DONE]\n\n"]])

    response, chunks = stream_with(conn)

    assert_equal 200, response.status
    assert_equal [{ 'n' => 1 }], chunks
    assert_equal 2, conn.requests.size
    assert_equal 1, @slept.size
  end

  def test_stream_idle_timeout_is_the_read_timeout
    conn = FakeConn.new([["data: [DONE]\n\n"]])
    stream_with(conn, stream_idle_timeout: 15)
    assert_equal 15, conn.requests.first.options.read_timeout
  end

  def test_stream_429_before_bytes_is_retried
    stub_request(:post, "#{URL}/chat")
      .to_return({ status: 429, body: '{}', headers: { 'Retry-After' => '2' } },
                 { status: 200, body: "data: {\"n\":1}\n\ndata: [DONE]\n\n" })

    chunks = []
    response = client.post_stream('chat') { |s| s.on_chunk { |c| chunks << c } }

    assert_equal 200, response.status
    assert_equal [{ 'n' => 1 }], chunks
    assert_equal [2.0], @slept
  end
end
