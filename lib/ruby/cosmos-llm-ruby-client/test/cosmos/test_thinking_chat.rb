# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'webmock/minitest'
require 'cosmos/llm/test_helper'

# An Anthropic endpoint answered from a queue, and a tool to run.
module ThinkingChatHelpers
  L = Cosmos::Llm
  ANTHROPIC = 'https://api.anthropic.com/v1/messages'

  # A tool the chat runs.
  Calc = Struct.new(:name) do
    def to_anthropic_schema = { name: 'calc', description: 'Evaluate arithmetic.', input_schema: { type: 'object' } }
    def call(input) = input['expr'] == '3*3' ? '9' : '?'
  end

  def anthropic(content, stop = 'end_turn', model: 'claude-opus-5-5')
    { 'id' => 'msg', 'type' => 'message', 'role' => 'assistant', 'model' => model, 'content' => content,
      'stop_reason' => stop, 'usage' => { 'input_tokens' => 10, 'output_tokens' => 5 } }
  end

  def text_reply(text, **options) = anthropic([{ 'type' => 'text', 'text' => text }], **options)

  def thinking_reply
    anthropic([{ 'type' => 'thinking', 'thinking' => 'Use calc.', 'signature' => 'SIG==' },
               { 'type' => 'tool_use', 'id' => 'toolu_1', 'name' => 'calc', 'input' => { 'expr' => '3*3' } }],
              'tool_use')
  end

  # Answers in order and returns the list the request bodies land in.
  def serve_anthropic(*replies)
    bodies = []
    stub_request(:post, ANTHROPIC).to_return do |request|
      bodies << JSON.parse(request.body)
      { status: 200, body: JSON.generate(replies.shift), headers: { 'Content-Type' => 'application/json' } }
    end
    bodies
  end

  def claude_chat(model = 'claude-opus-5-5')
    L.chat(provider: :anthropic, model: model, api_key: 'k').with_tools(Calc.new('calc'))
  end

  def block_types(body) = body['messages'].flat_map { |m| Array(m['content']).grep(Hash).map { |b| b['type'] } }
end

# with_thinking on a Chat: the tool loop, model switches, persistence.
class TestThinkingChat < Minitest::Test
  include ThinkingChatHelpers
  include Cosmos::Llm::TestHelper

  # Runs a tool loop with thinking, then (when given) a turn on +second+.
  def two_turns(second = nil, replies: [thinking_reply, text_reply('9')])
    bodies = serve_anthropic(*replies)
    chat = claude_chat.with_thinking(effort: :high)
    chat.ask('3*3?')
    chat.with_model(second).ask('thanks') if second
    [bodies, chat]
  end

  def test_tool_loop_replays_the_signed_block_unchanged
    assistant = two_turns.first[1]['messages'][1]

    assert_equal({ 'type' => 'thinking', 'thinking' => 'Use calc.', 'signature' => 'SIG==' }, assistant['content'][0])
    assert_equal 'tool_use', assistant['content'][1]['type']
  end

  def test_tool_loop_asks_for_adaptive_thinking_every_turn
    bodies, = two_turns

    assert_equal({ 'type' => 'adaptive' }, bodies[0]['thinking'])
    assert_equal([{ 'effort' => 'high' }] * 2, bodies.map { |b| b['output_config'] })
  end

  def test_switching_models_strips_the_block
    replies = [thinking_reply, text_reply('9'), text_reply('ok', model: 'claude-sonnet-5-5')]
    after, before = two_turns('claude-sonnet-5-5', replies: replies).first.values_at(2, 1).map { |b| block_types(b) }

    refute_includes after, 'thinking'
    assert_includes after, 'tool_use'
    assert_includes before, 'thinking', 'the same model still gets it'
  end

  def test_default_thinking_is_resolved_again_after_a_model_switch
    bodies = serve_anthropic(text_reply('a'), text_reply('b', model: 'claude-haiku-4-5'))
    chat = claude_chat.with_thinking
    chat.ask('one')
    chat.with_model('claude-haiku-4-5').ask('two')

    assert_equal 'medium', bodies[0].dig('output_config', 'effort')
    assert_equal({ 'type' => 'enabled', 'budget_tokens' => 8192 }, bodies[1]['thinking'])
  end

  def test_the_chat_keeps_the_setting_as_asked
    chat = claude_chat.with_thinking.with_model('claude-haiku-4-5')

    assert_equal L::Reasoning.default, chat.settings.thinking
  end

  def test_with_thinking_persists
    chat = L.chat(provider: :scripted).with_thinking(budget: 3000, split_think_tags: true)
    restored = L::Chat.from_h(JSON.parse(chat.to_json))

    assert_equal L::Reasoning.budget(3000), restored.settings.thinking
    assert restored.settings.split_think_tags
    assert_equal L::Reasoning.budget(3000), restored.completion_request.reasoning
  end

  def test_with_thinking_can_be_turned_off_or_removed
    chat = L.chat(provider: :scripted).with_thinking(:high)

    assert_equal L::Reasoning.off, chat.with_thinking(false).settings.thinking
    assert_nil chat.with_thinking(nil).completion_request.reasoning
  end

  def test_chat_sends_reasoning_through_stub_replies
    stub_replies('ok') do |script|
      L.chat(provider: :openai, model: 'gpt-5').with_thinking(:low).ask('hi')

      assert_equal L::Reasoning.effort(:low), script.last_request.reasoning
    end
  end
end

# <think> tags in reply text.
class TestThinkTags < Minitest::Test
  include ThinkingChatHelpers
  include Cosmos::Llm::TestHelper

  PIECES = ['Sure. <thi', 'nk>step one</th', "ink>\n\nNine."].freeze

  def split_stream(pieces)
    splitter = L::ThinkTags::Splitter.new
    pieces.each_with_index.flat_map do |text, i|
      splitter.push(L::StreamChunk.new(delta: text, finish_reason: (i == pieces.size - 1 ? 'stop' : nil)))
    end
  end

  def test_a_tag_split_across_three_chunks_is_extracted
    chunks = split_stream(PIECES)

    assert_equal 'Sure. Nine.', chunks.map(&:delta).join
    assert_equal 'step one', chunks.filter_map(&:thinking).map(&:text).join
    assert_equal 'stop', chunks.last.finish_reason
  end

  def test_whole_text_splits_the_same_way
    assert_equal ['step one', 'Sure. Nine.'], L::ThinkTags.split(PIECES.join)
    assert_equal ['', 'a < b'], L::ThinkTags.split('a < b')
  end

  def scripted_chunks
    L::Scripted::Chunks.new(chunks: [L::StreamChunk.text('<thi'), L::StreamChunk.text('nk>plan</thi'),
                                     L::StreamChunk.new(delta: 'nk>Done', finish_reason: 'stop')])
  end

  # Streams a reply with split_think_tags; returns it and the chunks seen.
  def stream_split
    seen = []
    message = L.new(:openai).reply(model: 'deepseek-r1', messages: [L::Message.user('go')],
                                   split_think_tags: true) { |c| seen << c }
    [message, seen]
  end

  def test_split_think_tags_on_a_streamed_reply
    stub_replies(scripted_chunks) do |script|
      message, seen = stream_split

      assert_equal %w[plan Done], [message.thinking, message.text]
      assert_equal %w[plan Done], [seen.filter_map(&:thinking).map(&:text).join, seen.map(&:delta).join]
      refute script.last_request.extra.key?('split_think_tags'), 'the option is not sent'
    end
  end

  def test_split_think_tags_on_a_whole_reply
    stub_replies('<think>plan</think>Done') do
      message = L.new(:openai).reply(model: 'qwq', messages: [L::Message.user('go')], split_think_tags: true)

      assert_equal %w[plan Done], [message.thinking, message.text]
      assert_kind_of L::Block::Thinking, message.content.first
    end
  end

  def test_a_chat_splits_when_asked
    stub_replies('<think>hm</think>Yes') do
      reply = L.chat(provider: :openai, model: 'qwq').with_thinking(nil, split_think_tags: true).ask('ok?')

      assert_equal %w[hm Yes], [reply.thinking, reply.text]
    end
  end
end
