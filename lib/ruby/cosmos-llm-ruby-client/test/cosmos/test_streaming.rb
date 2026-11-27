# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'event_stream_parser'
require 'webmock/minitest'

# Shared helpers: recorded SSE fixtures, replayed through the protocols.
module StreamingTestHelpers
  P = Cosmos::Llm::Protocols
  Chunk = Cosmos::Llm::StreamChunk

  STREAMS = File.expand_path('../golden/streams', __dir__)

  CASES = {
    'chat_completions' => [P::ChatCompletions, 'openai'],
    'anthropic_messages' => [P::AnthropicMessages, 'anthropic'],
    'gemini' => [P::Gemini, 'google']
  }.freeze

  def sse(name) = File.binread(File.join(STREAMS, "#{name}.sse"))

  def response_body(name) = JSON.parse(File.read(File.join(STREAMS, "#{name}_response.json")))

  # Splits +bytes+ into pieces of 1 to 7 bytes, as a network might.
  def fragments(bytes, seed)
    rng = Random.new(seed)
    pieces = []
    pieces << bytes.byteslice(pieces.sum(&:bytesize), rng.rand(1..7)) while pieces.sum(&:bytesize) < bytes.bytesize
    pieces
  end

  # Feeds fragments through the SSE parser and the protocol, as
  # Provider#stream does, and returns the chunks and the final message.
  def replay(protocol, provider, pieces)
    parser = EventStreamParser::Parser.new
    acc = Cosmos::Llm::StreamAccumulator.new
    state = protocol.stream_state
    chunks = []
    pieces.each do |piece|
      parser.feed(piece) do |_type, data|
        next if data == '[DONE]'

        new_chunks = protocol.parse_stream_event(JSON.parse(data), state)
        new_chunks.each { |c| acc.push(c) }
        chunks.concat(new_chunks)
      end
    end
    [chunks, protocol.stream_message(acc, state, provider: provider)]
  end

  def without_ids(message)
    message.to_h.tap { |h| h['content'].each { |b| b.delete('id') } }
  end
end

# Replays recorded streams and compares them with the non-streamed parse of
# the same exchange.
class TestStreaming < Minitest::Test
  include StreamingTestHelpers

  CASES.each do |name, (klass, provider)|
    define_method("test_#{name}_stream_equals_the_non_streamed_parse") do
      expected = without_ids(klass.new.parse_chat(response_body(name), provider: provider))

      [1, 2, 3].each do |seed|
        _, message = replay(klass.new, provider, fragments(sse(name), seed))

        assert_equal expected, without_ids(message), "#{name}, fragment seed #{seed}"
      end
    end

    define_method("test_#{name}_streams_two_parallel_tool_calls_and_usage") do
      chunks, message = replay(klass.new, provider, [sse(name)])

      assert_equal [{ 'city' => 'Boston' }, { 'city' => 'Zürich' }], message.tool_calls.map(&:input)
      assert_equal 'Checking both.', chunks.map(&:text).join
      refute_nil message.meta[:usage].total_tokens
    end
  end

  def test_anthropic_thinking_streams_as_deltas
    chunks, message = replay(P::AnthropicMessages.new, 'anthropic', [sse('anthropic_messages')])
    thinking = chunks.filter_map(&:thinking)

    assert_equal [Cosmos::Llm::ThinkingDelta::Text.new(index: 0, text: 'Two cities'),
                  Cosmos::Llm::ThinkingDelta::Text.new(index: 0, text: ', two calls.'),
                  Cosmos::Llm::ThinkingDelta::Signature.new(index: 0, signature: 'sig-1')], thinking
    assert_equal 'sig-1', message.content.first.signature
  end

  def test_anthropic_tool_indices_are_dense
    chunks, = replay(P::AnthropicMessages.new, 'anthropic', [sse('anthropic_messages')])

    assert_equal [0, 1], chunks.flat_map(&:tool_calls).map(&:index).uniq
  end

  def test_chat_completions_reads_streamed_reasoning
    event = { 'choices' => [{ 'delta' => { 'reasoning_content' => 'hmm' } }] }
    chunk = P::ChatCompletions.new.parse_stream_event(event).first

    assert_equal Cosmos::Llm::ThinkingDelta::Text.new(index: 0, text: 'hmm'), chunk.thinking
  end

  def test_round_trips_the_rust_stream_chunk_golden
    path = File.expand_path('../../../../rust/cosmos-llm-rust/tests/golden/stream_chunk_thinking.json', __dir__)
    skip 'Rust goldens not present' unless File.exist?(path)
    hash = JSON.parse(File.read(path))

    assert_equal hash, Chunk.from_h(hash).to_h
    assert_equal 'sig-abc', Chunk.from_h(hash).thinking.signature
  end

  def test_empty_chunks
    assert_empty Chunk.new
    refute_empty Chunk.text('x')
    assert_equal({}, Chunk.new.to_h)
  end
end

# The accumulator on its own: tool-call argument errors, and early ends.
class TestStreamAccumulator < Minitest::Test
  include StreamingTestHelpers

  def call_chunk(args, finish: nil)
    Chunk.new(tool_calls: [{ index: 0, id: 'c', name: 'f', arguments: args }], finish_reason: finish)
  end

  def test_invalid_tool_arguments_raise
    acc = Cosmos::Llm::StreamAccumulator.new.push(call_chunk('{"a":', finish: 'tool_calls'))

    error = assert_raises(Cosmos::Llm::ToolCallParseError) { acc.to_message }
    refute_kind_of Cosmos::Llm::ToolCallTruncatedError, error
  end

  def test_arguments_cut_by_the_output_limit_raise_truncated
    acc = Cosmos::Llm::StreamAccumulator.new.push(call_chunk('{"a":', finish: 'length'))

    assert_raises(Cosmos::Llm::ToolCallTruncatedError) { acc.to_message }
  end

  def test_empty_arguments_are_an_empty_object
    acc = Cosmos::Llm::StreamAccumulator.new.push(call_chunk('', finish: 'tool_calls'))

    assert_equal({}, acc.to_message.tool_calls.first.input)
  end

  def test_an_early_end_keeps_what_arrived
    acc = Cosmos::Llm::StreamAccumulator.new << Chunk.text('Partial')
    message = acc.to_message(provider: 'openai')

    assert_equal 'Partial', message.text
    assert_nil message.meta[:finish_reason]
    assert acc.truncated?
  end
end

# Provider#stream end to end over HTTP.
class TestProviderStream < Minitest::Test
  include StreamingTestHelpers

  OPENAI_URL = 'https://api.openai.com/v1/chat/completions'

  def stub_sse(url, body)
    stub_request(:post, url).to_return(status: 200, body: body, headers: { 'Content-Type' => 'text/event-stream' })
  end

  def openai = Cosmos::Llm::Providers::OpenAI.new(api_key: 'k')

  def test_returns_the_message_and_yields_chunks
    stub_sse(OPENAI_URL, sse('chat_completions'))
    seen = []
    message = openai.stream(model: 'gpt-4o', messages: [{ role: 'user', content: 'hi' }]) { |c| seen << c }

    assert(seen.all?(Chunk))
    assert_equal 'Checking both.', message.text
    assert_equal [16, 70], [message.meta[:usage].cache_read_tokens, message.meta[:usage].total_tokens]
  end

  def test_anthropic_and_gemini_return_messages
    stub_sse('https://api.anthropic.com/v1/messages', sse('anthropic_messages'))
    stub_sse(/streamGenerateContent/, sse('gemini'))

    claude = Cosmos::Llm::Providers::Anthropic.new(api_key: 'k').stream(model: 'claude-sonnet-4-5', messages: [])
    gemini = Cosmos::Llm::Providers::Google.new(api_key: 'k').stream(model: 'gemini-2.5-flash', messages: [])

    assert_equal %w[tool_use STOP], [claude.meta[:finish_reason], gemini.meta[:finish_reason]]
  end

  def test_asks_for_usage_on_the_last_chunk
    stub = stub_sse(OPENAI_URL, "data: [DONE]\n\n")
           .with(body: hash_including('stream_options' => { 'include_usage' => true }))
    openai.stream(model: 'gpt-4o', messages: [])

    assert_requested stub
  end

  def test_keeps_the_callers_stream_options
    stub = stub_sse(OPENAI_URL, "data: [DONE]\n\n").with(body: hash_including('stream_options' => { 'x' => 1 }))
    openai.stream(model: 'gpt-4o', messages: [], stream_options: { 'x' => 1 })

    assert_requested stub
  end

  def test_mistral_does_not_send_stream_options
    stub = stub_sse('https://api.mistral.ai/v1/chat/completions', "data: [DONE]\n\n")
           .with { |req| !JSON.parse(req.body).key?('stream_options') }
    Cosmos::Llm::Providers::Mistral.new(api_key: 'k').stream(model: 'm', messages: [])

    assert_requested stub
  end

  def test_a_mid_stream_error_raises_after_earlier_chunks
    body = "data: #{JSON.generate(choices: [{ delta: { content: 'Hello' } }])}\n\n" \
           "data: #{JSON.generate(error: { message: 'Overloaded', type: 'server_error' })}\n\n"
    stub_sse(OPENAI_URL, body)
    seen = []

    error = assert_raises(Cosmos::Llm::ServerError) { openai.stream(model: 'm', messages: []) { |c| seen << c.text } }
    assert_equal ['Hello'], seen
    assert_match(/Overloaded/, error.message)
  end

  def test_an_anthropic_error_event_maps_its_type
    body = "event: error\ndata: #{JSON.generate(type: 'error', error: { type: 'rate_limit_error', message: 'slow' })}\n\n"
    stub_sse('https://api.anthropic.com/v1/messages', body)

    assert_raises(Cosmos::Llm::RateLimitError) do
      Cosmos::Llm::Providers::Anthropic.new(api_key: 'k').stream(model: 'c', messages: [])
    end
  end

  def test_a_truncated_stream_returns_a_partial_message
    stub_sse(OPENAI_URL, "data: #{JSON.generate(choices: [{ delta: { content: 'Half' } }])}\n\n")
    message = openai.stream(model: 'm', messages: [])

    assert_equal 'Half', message.text
    assert_nil message.meta[:finish_reason]
  end

  def test_a_stream_cut_inside_tool_arguments_raises_truncated
    delta = { tool_calls: [{ index: 0, id: 'c', function: { name: 'f', arguments: '{"a":' } }] }
    stub_sse(OPENAI_URL, "data: #{JSON.generate(choices: [{ delta: delta }])}\n\n")

    assert_raises(Cosmos::Llm::ToolCallTruncatedError) { openai.stream(model: 'm', messages: []) }
  end
end
