# frozen_string_literal: true

require 'test_helper'
require 'json'

# CompletionRequest is the input IR of every protocol. It shares the Rust
# serde shape, and lowers the legacy options hash without losing a key.
class TestCompletionRequest < Minitest::Test
  R = Cosmos::Llm::CompletionRequest
  M = Cosmos::Llm::Message

  RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust/tests/golden/completion_request.json', __dir__)
  GOLDEN = File.expand_path('../golden/protocols/request.json', __dir__)

  def test_round_trips_the_rust_golden
    skip 'Rust goldens not present' unless File.exist?(RUST_GOLDEN)

    json = JSON.parse(File.read(RUST_GOLDEN))
    req = R.from_h(json)

    assert_equal 'claude-sonnet-4-6', req.model
    assert_equal :ephemeral_long, req.messages.first.cache
    assert_equal :ephemeral, req.cache_tools
    assert_equal({ 'type' => 'budget', 'tokens' => 2048 }, req.reasoning)
    assert_equal json, req.to_h
  end

  def test_round_trips_the_protocol_golden
    json = JSON.parse(File.read(GOLDEN))

    assert_equal json, R.from_h(json).to_h
  end

  def test_from_options_reads_fields_and_keeps_the_rest_as_extra
    req = R.from_options(model: 'm', 'temperature' => 0.5, messages: [{ role: 'user', content: 'hi' }],
                         response_format: { type: 'json_object' }, 'reasoning' => { 'effort' => 'high' })

    assert_equal 'm', req.model
    assert_in_delta 0.5, req.temperature
    assert_equal [{ role: 'user', content: 'hi' }], req.messages
    assert_equal({ 'response_format' => { type: 'json_object' }, 'reasoning' => { 'effort' => 'high' } }, req.extra)
    assert_nil req.reasoning, 'a reasoning key in an options hash is the provider field, not the IR one'
  end

  def test_to_options_gives_back_the_legacy_hash_with_string_keys
    opts = { model: 'm', messages: [{ role: 'user', content: 'hi' }], max_tokens: 5, stream_options: { a: 1 } }

    assert_equal({ 'model' => 'm', 'messages' => [{ role: 'user', content: 'hi' }], 'max_tokens' => 5,
                   'stream_options' => { a: 1 } }, R.from_options(opts).to_options)
  end

  def test_to_options_leaves_out_empty_messages
    refute R.from_options(model: 'gpt2', inputs: 'x').to_options.key?('messages')
  end

  def test_from_options_passes_a_request_through
    req = R.new(model: 'm')

    assert_same req, R.from_options(req)
  end

  def test_ir_messages
    assert R.new(messages: [M.user('hi')]).ir_messages?
    refute R.new(messages: [{ role: 'user', content: 'hi' }]).ir_messages?
  end

  # The tool loop appends to the array it passed; the request must not
  # freeze it.
  def test_from_options_leaves_the_callers_messages_unfrozen
    messages = [{ role: 'user', content: 'hi' }]
    request = R.from_options(messages: messages)

    refute_predicate messages, :frozen?
    assert_predicate request.messages, :frozen?
  end
end
