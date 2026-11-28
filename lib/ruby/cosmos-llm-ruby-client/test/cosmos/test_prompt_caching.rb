# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'cosmos/llm/test_helper'

# Shared names and fixtures for the prompt-caching tests.
module CachingTestHelpers
  L = Cosmos::Llm
  P = L::Protocols
  R = L::CompletionRequest
  Message = L::Message

  GOLDEN = File.expand_path('../golden/protocols', __dir__)

  def golden(name) = JSON.parse(File.read(File.join(GOLDEN, "#{name}.json")))

  # Compares +actual+ with a golden file; GOLDEN_WRITE=1 rewrites it.
  def assert_golden(name, actual)
    actual = JSON.parse(JSON.generate(actual))
    path = File.join(GOLDEN, "#{name}.json")
    File.write(path, "#{JSON.pretty_generate(actual)}\n") if ENV['GOLDEN_WRITE']

    assert_equal JSON.parse(File.read(path)), actual
  end

  def cache_request(model, hint = :ephemeral)
    R.from_h(golden('cache_request')).with(model: model).with_default_cache_breakpoints(hint)
  end

  # The hashes in +value+ that carry +cache_control+.
  def marks(value)
    case value
    when Array then value.flat_map { |v| marks(v) }
    when Hash then (value.key?('cache_control') ? [value] : []) + value.values.flat_map { |v| marks(v) }
    else []
    end
  end

  # +value+ with every +cache_control+ removed.
  def unmarked(value)
    case value
    when Array then value.map { |v| unmarked(v) }
    when Hash then value.except('cache_control').transform_values { |v| unmarked(v) }
    else value
    end
  end

  def anthropic_body(request) = JSON.parse(JSON.generate(P::AnthropicMessages.new.render_chat(request)))
end

# Breakpoint placement and the Anthropic wire shape.
class TestCacheBreakpoints < Minitest::Test
  include CachingTestHelpers

  def test_golden_anthropic_cache_request
    body = anthropic_body(cache_request('claude-opus-5-5'))

    assert_golden 'anthropic_messages_cache_request', body
    assert_equal 4, marks(body).size
  end

  def test_breakpoints_sit_on_tools_system_and_the_two_newest_messages
    body = anthropic_body(cache_request('claude-opus-5-5'))

    assert_equal([false, true], body['tools'].map { |t| t.key?('cache_control') })
    assert_equal({ 'type' => 'ephemeral' }, body['system'].last['cache_control'])
    assert_equal [0, 0, 2], body['messages'].map { |m| marks(m).size }, 'the result turn holds both'
  end

  def test_one_hour_ttl
    body = anthropic_body(cache_request('claude-opus-5-5', :ephemeral_long))

    assert(marks(body).all? { |m| m['cache_control'] == { 'type' => 'ephemeral', 'ttl' => '1h' } })
  end

  # Six chat messages and a system message, every one hinted, plus tools.
  def overfull_request
    msgs = Array.new(6) { |i| Message.new(role: i.even? ? :user : :assistant, content: "m#{i}", cache: :ephemeral) }
    system = Message.new(role: :system, content: 's', cache: :ephemeral)
    R.new(model: 'claude-opus-5-5', messages: [system, *msgs], tools: [{ 'name' => 't', 'input_schema' => {} }],
          cache_tools: :ephemeral)
  end

  def test_never_more_than_four_breakpoints
    body = anthropic_body(overfull_request)

    assert_equal 4, marks(body).size
    assert_equal([0, 0, 0, 0, 1, 1], body['messages'].map { |m| marks(m).size }, 'the oldest go first')
    assert body['tools'].last.key?('cache_control')
  end

  def test_applying_twice_moves_rather_than_adds
    req = cache_request('claude-opus-5-5')
    again = req.with(messages: [*req.messages, Message.assistant('16')]).with_default_cache_breakpoints

    assert_equal([true, false, false, false, true, true], again.messages.map { |m| !m.cache.nil? })
  end

  def test_other_protocols_send_no_cache_control
    req = cache_request('gpt-5')

    assert_empty marks(P::ChatCompletions.new.render_chat(req, provider: 'openai'))
    assert_empty marks(JSON.parse(JSON.generate(P::Gemini.new.render_chat(req))))
  end

  def test_golden_chat_completions_cache_request_with_canonical_arguments
    body = P::ChatCompletions.new.render_chat(cache_request('gpt-5'), provider: 'openai')

    assert_golden 'chat_completions_cache_request', body
    assert_equal '{"digits":2,"expr":"3*3"}', body['messages'][2]['tool_calls'][0]['function']['arguments']
  end

  def test_openrouter_forwards_hints_as_content_parts
    protocol = P::ChatCompletions.new(reasoning: :openrouter)
    body = protocol.render_chat(cache_request('anthropic/claude-opus-5-5'), provider: 'openrouter')

    assert_golden 'openrouter_cache_request', body
    assert_equal [{ 'type' => 'text', 'text' => 'You are a careful calculator.',
                    'cache_control' => { 'type' => 'ephemeral' } }], body['messages'][0]['content']
  end
end

# Cache tokens in Usage and Cost.
class TestCacheUsage < Minitest::Test
  include CachingTestHelpers

  RAW = { 'input_tokens' => 10, 'output_tokens' => 5, 'cache_read_input_tokens' => 1000,
          'cache_creation_input_tokens' => 300,
          'cache_creation' => { 'ephemeral_5m_input_tokens' => 100, 'ephemeral_1h_input_tokens' => 200 } }.freeze

  def test_anthropic_reports_reads_writes_and_long_writes
    usage = P::AnthropicMessages.usage(RAW)

    assert_equal [1310, 1000, 300, 200],
                 [usage.prompt_tokens, usage.cache_read_tokens, usage.cache_write_tokens, usage.cache_write_long_tokens]
  end

  def test_long_writes_cost_twice_the_input_price
    pricing = L::Pricing.new(input: 1.0, output: 5.0, cache_read: 0.1, cache_write: 1.25)
    cost = L::Cost.for(P::AnthropicMessages.usage(RAW), pricing)

    assert_in_delta (100 * 1.25 + 200 * 2.0) / 1e6, cost.cache_write
  end

  def test_long_writes_sum_and_round_trip
    usage = P::AnthropicMessages.usage(RAW)

    assert_equal 400, (usage + usage).cache_write_long_tokens
    assert_equal usage, L::Usage.from_h(JSON.parse(usage.to_json))
  end
end
