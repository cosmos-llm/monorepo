# frozen_string_literal: true

require 'test_helper'
require 'json'

class TestMessage < Minitest::Test
  M = Cosmos::Llm::Message
  B = Cosmos::Llm::Block

  GOLDEN = File.expand_path('../golden', __dir__)
  # The Rust client's fixtures, shared when the gem sits in the monorepo.
  RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust/tests/golden', __dir__)

  def golden(dir, name)
    path = File.join(dir, "#{name}.json")
    skip "#{path} not present" unless File.exist?(path)

    JSON.parse(File.read(path))
  end

  def assert_round_trip(json)
    msg = M.from_h(json)

    assert_equal json, msg.to_h
    assert_equal msg, M.from_h(msg.to_h)
    assert_equal msg, M.from_h(JSON.parse(JSON.generate(msg)))
  end

  def test_rust_golden_message_blocks
    assert_round_trip golden(RUST_GOLDEN, 'message_blocks')
  end

  def test_rust_golden_message_tool_result
    json = golden(RUST_GOLDEN, 'message_tool_result')
    assert_round_trip json

    msg = M.from_h(json)

    assert msg.tool_result?
    assert_equal 'toolu_1', msg.tool_result_id
    assert msg.tool_results.first.is_error
  end

  def test_rust_golden_completion_request_messages
    golden(RUST_GOLDEN, 'completion_request')['messages'].each { |m| assert_round_trip m }
  end

  def test_extended_golden_round_trips
    assert_round_trip golden(GOLDEN, 'message_extended')
    assert_round_trip golden(GOLDEN, 'message_assistant_origin')
    golden(GOLDEN, 'history').each { |m| assert_round_trip m }
  end

  def test_every_block_type_round_trips
    blocks = [
      B::Text.new(text: 'a', cache: :ephemeral),
      B::Image.base64('image/png', "\x01\x02\x03".b),
      B::Image.url('https://x/y.png'),
      B::Document.new(source: B::Source.file_id('file-1'), mime_type: 'application/pdf'),
      B::Audio.new(source: B::Source.base64('audio/wav', 'UklGRg==')),
      B::Thinking.new(text: 'hm', signature: 'sig', origin: { provider: 'anthropic', model: 'm' }),
      B::RedactedThinking.new(data: 'xx'),
      B::ToolUse.new(id: 'call_1', name: 'read', input: { 'p' => 1 }, provider_id: 'toolu_1'),
      B::ToolResult.new(tool_use_id: 'call_1', content: [B::Text.new(text: 'ok'), B::Image.url('u')], is_error: true)
    ]
    blocks.each do |block|
      assert_equal block, B.from_h(block.to_h), block.class.name
      assert_equal block, B.from_h(JSON.parse(JSON.generate(block.to_h))), block.class.name
    end
  end

  def test_base64_image_encodes_bytes
    assert_equal 'AQID', B::Image.base64('image/png', "\x01\x02\x03".b).source.data
  end

  def test_unset_extension_fields_are_not_written
    assert_equal({ 'type' => 'thinking', 'text' => 't' }, B::Thinking.new(text: 't').to_h)
    assert_equal({ 'type' => 'tool_use', 'id' => 'c', 'name' => 'n', 'input' => {} },
                 B::ToolUse.new(id: 'c', name: 'n').to_h)
  end

  def test_meta_is_written_without_raw
    msg = M.new(role: :assistant, content: 'x', meta: { finish_reason: 'stop', raw: { 'big' => true } })

    assert_equal({ 'finish_reason' => 'stop' }, msg.to_h['meta'])
    assert_equal({ 'big' => true }, msg.meta[:raw])
    refute M.new(role: :user, content: 'x').to_h.key?('meta')
  end

  def test_accessors
    msg = M.assistant([
                        B::Thinking.new(text: 'one '), B::Text.new(text: 'a'),
                        B::Thinking.new(text: 'two'), B::Text.new(text: 'b'),
                        B::ToolUse.new(name: 'x')
                      ])

    assert_equal 'ab', msg.text
    assert_equal 'one two', msg.thinking
    assert_equal ['x'], msg.tool_calls.map(&:name)
    assert msg.tool_call?
    refute msg.tool_result?
    assert_nil M.user('hi').thinking
  end

  def test_tool_result_constructor
    msg = M.tool_result('call_1', 'ok', is_error: true)

    assert_equal :tool, msg.role
    assert_equal 'ok', msg.text
    assert_equal 'call_1', msg.tool_result_id
    assert msg.tool_results.first.is_error
  end

  def test_with_returns_a_modified_copy
    msg = M.user('hi')
    copy = msg.with(cache: :ephemeral)

    assert_nil msg.cache
    assert_equal :ephemeral, copy.cache
    assert_equal msg.content, copy.content
  end

  def test_values_are_frozen
    msg = M.user('hi')

    assert_predicate msg.content, :frozen?
    assert_predicate msg.meta, :frozen?
  end

  def test_tool_use_assigns_its_own_id
    first = B::ToolUse.new(name: 'a', provider_id: 'toolu_x')
    second = B::ToolUse.new(name: 'a', provider_id: 'toolu_x')

    assert_match(/\Acall_[0-9a-f]{24}\z/, first.id)
    refute_equal first.id, second.id
    assert_equal 'toolu_x', first.provider_id
    assert_equal first.id, first.with(name: 'b').id
  end

  def test_legacy_string_content
    assert_equal M.user('hello'), M.from_h({ role: 'user', content: 'hello' })
    assert_equal M.user('hello'), M.from_h({ 'role' => 'user', 'content' => 'hello' })
    assert_empty M.from_h({ role: 'assistant', content: '' }).content
    assert_empty M.from_h({ role: 'assistant', content: nil }).content
  end

  def test_legacy_openai_tool_shapes
    assistant = M.from_h({ role: 'assistant', content: nil,
                           tool_calls: [{ id: 'c1', type: 'function',
                                          function: { name: 'calc', arguments: '{"a":1}' } }] })
    result = M.from_h({ role: 'tool', tool_call_id: 'c1', content: '2' })

    assert_equal [B::ToolUse.new(id: 'c1', name: 'calc', input: { 'a' => 1 })], assistant.content
    assert_equal 'c1', result.tool_result_id
    assert_equal '2', result.text
  end

  def test_legacy_flat_tool_calls
    msg = M.from_h({ 'role' => 'assistant', 'content' => 'x',
                     'tool_calls' => [{ 'id' => 'c', 'name' => 'n', 'input' => { 'k' => 'v' } }] })

    assert_equal 'x', msg.text
    assert_equal [{ 'k' => 'v' }], msg.tool_calls.map(&:input)
  end

  def test_legacy_anthropic_blocks
    assistant = M.from_h({ role: 'assistant', content: [
                           { 'type' => 'thinking', 'thinking' => 'hm', 'signature' => 's' },
                           { 'type' => 'tool_use', 'id' => 't1', 'name' => 'n', 'input' => {} }
                         ] })
    result = M.from_h({ role: 'user', content: [{ 'type' => 'tool_result', 'tool_use_id' => 't1',
                                                  'content' => 'done' }] })

    assert_equal 'hm', assistant.thinking
    assert_equal 'done', result.text
    assert result.tool_result?
  end

  def test_unknown_block_types_are_skipped_with_a_warning
    msg = nil
    _, err = capture_io do
      msg = M.from_h({ 'role' => 'assistant',
                       'content' => [{ 'type' => 'hologram' }, { 'type' => 'text', 'text' => 'ok' }] })
    end

    assert_equal 'ok', msg.text
    assert_match(/hologram/, err)
    assert_raises(ArgumentError) { B.from_h({ 'type' => 'hologram' }) }
  end

  def test_rejects_bad_values
    assert_raises(ArgumentError) { M.new(role: :developer) }
    assert_raises(ArgumentError) { B::Text.new(text: 'x', cache: :forever) }
    assert_raises(ArgumentError) { B::Source.new(kind: :ftp) }
  end
end
