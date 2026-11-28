# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'webmock/minitest'
require 'cosmos/llm/test_helper'

# Chats with caching on, and the bytes they send.
module CachingChatHelpers
  L = Cosmos::Llm
  P = L::Protocols
  PROTOCOLS = { 'anthropic' => P::AnthropicMessages, 'openai' => P::ChatCompletions, 'google' => P::Gemini }.freeze
  CALC = { name: 'calc', description: 'Evaluate arithmetic.',
           input_schema: { type: 'object', properties: { expr: { type: 'string' } } } }.freeze

  # Runs two turns (one with a tool call answered by hand) under
  # stub_replies and returns the requests the chat sent.
  def two_turns(**caching)
    stub_replies(L::Scripted.tool_call(:calc, expr: '3*3'), 'Nine.', 'Sixteen.') do |script|
      chat = L.chat(provider: :openai, model: 'm').with_instructions('Be exact.').with_tools(CALC)
              .with_caching(**caching)
      chat.ask('3*3?')
      chat.add_tool_result(chat.messages.last.tool_calls.first.id, '9').complete
      chat.ask('4*4?')
      [script.requests, chat]
    end
  end

  # The wire body +protocol+ renders for +request+, as JSON text.
  def wire(slug, request, tools)
    protocol = PROTOCOLS.fetch(slug)
    lowered = request.with(tools: L::ToolSchema.lower(tools, protocol))
    JSON.generate(protocol.new.render_chat(lowered, provider: slug))
  end

  # +json+ with every +cache_control+ removed, parsed.
  def unmarked(json) = JSON.parse(json.gsub(/,"cache_control":\{[^}]*\}/, ''))
end

# The request a chat sends is the same bytes each time it is built.
class TestCachingByteStability < Minitest::Test
  include CachingChatHelpers
  include Cosmos::Llm::TestHelper

  def test_the_same_turn_renders_byte_identical_requests
    _, chat = two_turns

    PROTOCOLS.each_key do |slug|
      assert_equal wire(slug, chat.completion_request, chat.tools), wire(slug, chat.completion_request, chat.tools)
    end
  end

  # Tool-call ids are ours and random per chat; everything else must match.
  def same_ids(json) = json.gsub(/call_\h{24}/, 'call_ID')

  def test_two_identical_chats_render_the_same_bytes_apart_from_call_ids
    first, chat = two_turns
    second, = two_turns

    PROTOCOLS.each_key do |slug|
      assert_equal(first.map { |r| same_ids(wire(slug, r, chat.tools)) },
                   second.map { |r| same_ids(wire(slug, r, chat.tools)) }, slug)
    end
  end

  def anthropic_bodies
    requests, chat = two_turns
    requests.map { |r| unmarked(wire('anthropic', r, chat.tools)) }
  end

  def test_each_request_starts_with_the_previous_one
    anthropic_bodies.each_cons(2) do |before, after|
      assert_equal before.values_at('system', 'tools'), after.values_at('system', 'tools')
      assert_equal before['messages'][0...-1], after['messages'].first(before['messages'].size - 1)
    end
  end

  def test_breakpoints_never_exceed_four
    requests, chat = two_turns
    counts = requests.map { |r| wire('anthropic', r, chat.tools).scan('"cache_control"').size }

    assert_equal [3, 4, 4], counts, 'tools, system, and up to two messages'
  end

  def saved_chat
    chat = L.chat(provider: :openai, model: 'gpt-5', api_key: 'k').with_tools(CALC).with_caching(ttl: '1h', key: 't')
    %w[one two three].each_with_index { |text, i| chat.add_message(role: i.odd? ? :assistant : :user, content: text) }
    chat
  end

  def test_a_reloaded_chat_renders_the_same_request
    chat = saved_chat
    restored = L::Chat.from_h(JSON.parse(chat.to_json), api_key: 'k')

    PROTOCOLS.each_key do |slug|
      assert_equal wire(slug, chat.completion_request, chat.tools), wire(slug, restored.completion_request, chat.tools)
    end
  end
end

# with_caching settings.
class TestWithCaching < Minitest::Test
  include CachingChatHelpers

  def chat = L.chat(provider: :openai, model: 'gpt-5', api_key: 'k').with_tools(CALC)

  def test_key_goes_to_chat_completions_requests
    req = chat.with_caching(key: 'tenant-1').tap { |c| c.add_message(L::Message.user('hi')) }.completion_request

    assert_equal 'tenant-1', req.extra['prompt_cache_key']
    assert_equal :ephemeral, req.cache_tools
  end

  def test_key_is_not_sent_to_anthropic
    claude = L.chat(provider: :anthropic, model: 'claude-opus-5-5', api_key: 'k').with_caching(key: 'x')

    refute claude.completion_request.extra.key?('prompt_cache_key')
  end

  def test_caching_persists_and_turns_off
    cached = chat.with_caching(ttl: '1h')

    assert_equal L::CachePolicy.new(ttl: '1h'), L::Chat.from_h(JSON.parse(cached.to_json)).settings.caching
    assert_nil cached.with_caching(false).completion_request.cache_tools
  end

  def test_an_unknown_ttl_is_rejected
    assert_raises(ArgumentError) { chat.with_caching(ttl: '2d') }
  end
end

# The Anthropic wire body of a cached chat, end to end.
class TestCachingOverHttp < Minitest::Test
  include CachingChatHelpers

  ANTHROPIC = 'https://api.anthropic.com/v1/messages'

  def reply(text)
    { 'id' => 'msg', 'type' => 'message', 'role' => 'assistant', 'model' => 'claude-opus-5-5',
      'content' => [{ 'type' => 'text', 'text' => text }], 'stop_reason' => 'end_turn',
      'usage' => { 'input_tokens' => 3, 'output_tokens' => 1, 'cache_read_input_tokens' => 900 } }
  end

  def serve(bodies)
    stub_request(:post, ANTHROPIC).to_return do |request|
      bodies << request.body
      { status: 200, body: JSON.generate(reply('ok')), headers: { 'Content-Type' => 'application/json' } }
    end
  end

  def test_sent_bodies_carry_the_breakpoints_and_usage_reads_the_cache
    serve(bodies = [])
    chat = L.chat(provider: :anthropic, model: 'claude-opus-5-5', api_key: 'k').with_instructions('Be exact.')
            .with_tools(CALC).with_caching
    chat.ask('one')

    assert_equal 900, chat.ask('two').meta[:usage].cache_read_tokens
    assert_equal([3, 4], bodies.map { |b| b.scan('"cache_control"').size })
  end
end
