# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'webmock/minitest'
require 'cosmos/llm/test_helper'
require 'cosmos/llm/protocols/cohere_chat'
require 'cosmos/llm/protocols/huggingface_inference'

# Fixtures shared by the structured-output tests.
module StructuredOutputFixtures
  P = Cosmos::Llm::Protocols
  R = Cosmos::Llm::CompletionRequest
  S = Cosmos::Llm::ResponseSchema
  Message = Cosmos::Llm::Message

  GOLDEN = File.expand_path('../golden/protocols', __dir__)
  ANTHROPIC = 'https://api.anthropic.com/v1/messages'
  GEMINI = %r{https://generativelanguage\.googleapis\.com/v1beta/models/gemini-2\.5-flash:generateContent}

  CASES = {
    'chat_completions' => [P::ChatCompletions, 'gpt-4o', 'openai'],
    'anthropic_messages' => [P::AnthropicMessages, 'claude-sonnet-4-5', 'anthropic'],
    'gemini' => [P::Gemini, 'gemini-2.5-flash', 'google']
  }.freeze

  SCHEMA = { 'type' => 'object', 'properties' => { 'city' => { 'type' => 'string' } }, 'required' => ['city'],
             'additionalProperties' => false }.freeze

  # Stands in for a Cosmos::Llm::Signature class.
  Signature = Struct.new(:name) do
    def output_json_schema = SCHEMA
  end

  def golden(name) = JSON.parse(File.read(File.join(GOLDEN, "#{name}.json")))

  def as_json(value) = JSON.parse(JSON.generate(value))

  def schema_request(model) = R.from_h(golden('schema_request')).with(model: model)

  def request(**options) = R.new(model: 'm', messages: [Message.user('hi')], **options)
end

# Lowering per protocol: golden wire JSON for one schema request on each
# protocol, and the cases each one accepts or rejects.
class TestStructuredOutputProtocols < Minitest::Test
  include StructuredOutputFixtures

  # --- golden wire fixtures ---------------------------------------------

  CASES.each do |name, (klass, model, provider)|
    define_method("test_#{name}_renders_the_schema_request") do
      assert_equal golden("#{name}_schema_request"),
                   as_json(klass.new.render_chat(schema_request(model), provider: provider))
    end

    define_method("test_#{name}_accepts_the_schema_request") do
      assert_nil klass.new.check_options!(:chat, schema_request(model), provider: provider)
      assert_predicate klass.new, :structured_output?
    end
  end

  def test_the_schema_request_round_trips_as_the_rust_shape
    req = R.from_h(golden('schema_request'))

    assert_equal golden('schema_request'), req.to_h
    assert_equal 'place', req.schema.name
    assert req.schema.strict
    assert_equal %w[city country landmarks], req.schema.schema['required']
  end

  # --- protocol specifics -----------------------------------------------

  def test_anthropic_keeps_other_output_config_fields
    req = request(extra: { 'output_config' => { 'effort' => 'low' } }).with_schema(SCHEMA)
    body = P::AnthropicMessages.new.render_chat(req)

    assert_equal 'low', body['output_config']['effort']
    assert_equal({ 'type' => 'json_schema', 'schema' => SCHEMA }, body['output_config']['format'])
    refute body.key?('response_format')
  end

  def test_anthropic_lowers_a_schema_with_legacy_messages_too
    req = R.from_options(model: 'c', messages: [{ role: 'user', content: 'hi' }]).with_schema(SCHEMA)
    body = P::AnthropicMessages.new.render_chat(req)

    assert_equal SCHEMA, body['output_config']['format']['schema']
    refute body.key?('response_format')
  end

  def test_anthropic_rejects_a_json_mode_without_a_schema
    req = request(extra: { response_format: { type: 'json_object' } })
    error = assert_raises(Cosmos::Llm::UnsupportedParameterError) do
      P::AnthropicMessages.new.check_options!(:chat, req, provider: 'anthropic')
    end

    assert_equal 'response_format', error.parameter
  end

  def test_gemini_json_mode_sets_only_the_mime_type
    req = request(extra: { response_format: { type: 'json_object' } })
    config = as_json(P::Gemini.new.render_chat(req))['generationConfig']

    assert_equal({ 'responseMimeType' => 'application/json' }, config)
  end

  def test_gemini_rejects_other_response_format_types
    req = request(extra: { response_format: { type: 'text' } })

    assert_raises(Cosmos::Llm::UnsupportedParameterError) { P::Gemini.new.check_options!(:chat, req) }
  end

  def test_protocols_without_structured_output_raise_instead_of_dropping_it
    [P::CohereChat, P::HuggingfaceInference].each do |klass|
      refute_predicate klass.new, :structured_output?
      error = assert_raises(Cosmos::Llm::UnsupportedParameterError) do
        klass.new.check_options!(:chat, request.with_schema(SCHEMA), provider: 'x')
      end
      assert_equal 'response_format', error.parameter
    end
  end

  def test_a_provider_raises_before_sending
    client = Cosmos::Llm::Client.new(:cohere, api_key: 'k')

    assert_raises(Cosmos::Llm::UnsupportedParameterError) do
      client.with_schema(SCHEMA).completion(model: 'command-r', messages: [{ role: 'user', content: 'hi' }])
    end
  end
end

# The ResponseSchema IR and its place in CompletionRequest.
class TestResponseSchema < Minitest::Test
  include StructuredOutputFixtures

  # --- ResponseSchema ---------------------------------------------------

  def test_coerce_reads_a_plain_schema_with_symbol_keys
    schema = S.coerce({ type: 'object', properties: { city: { type: 'string' } } })

    assert_equal 'response', schema.name
    assert schema.strict
    assert_equal({ 'city' => { 'type' => 'string' } }, schema.schema['properties'])
    assert_predicate schema.schema, :frozen?
  end

  def test_coerce_reads_the_wrapper_and_the_response_format
    wrapper = S.coerce({ name: 'city', schema: SCHEMA, strict: false })
    format = S.coerce(wrapper.to_response_format)

    assert_equal S.new(name: 'city', schema: SCHEMA, strict: false), wrapper
    assert_equal wrapper, format
    assert_equal wrapper, S.from_h(wrapper.to_h)
  end

  def test_coerce_uses_a_signature_and_its_name
    schema = S.coerce(Signature.new('MyApp::FindCity'))

    assert_equal 'MyApp_FindCity', schema.name
    assert_equal SCHEMA, schema.schema
    assert_equal 'response', S.coerce(Signature.new(nil)).name
  end

  def test_coerce_calls_to_json_schema
    obj = Object.new
    def obj.to_json_schema = { name: 'x', schema: { 'type' => 'object' } }

    assert_equal S.new(name: 'x', schema: { 'type' => 'object' }), S.coerce(obj)
  end

  def test_name_and_strict_given_to_coerce_win
    schema = S.coerce({ name: 'a', schema: SCHEMA }, name: 'b c', strict: false)

    assert_equal 'b_c', schema.name
    refute schema.strict
  end

  def test_names_are_cut_to_what_openai_accepts
    assert_equal 'a_b-c', S.sanitize_name('a b-c!')
    assert_equal 64, S.sanitize_name('x' * 100).size
    assert_equal 'response', S.sanitize_name('!!!')
  end

  def test_coerce_rejects_what_is_not_a_schema
    assert_nil S.coerce(nil)
    assert_raises(ArgumentError) { S.coerce('not a schema') }
    assert_raises(ArgumentError) { S.new(schema: [1]) }
  end

  # --- CompletionRequest ------------------------------------------------

  def test_with_schema_sets_and_removes_the_response_format
    req = request.with_schema(SCHEMA, name: 'city')

    assert_equal 'json_schema', req.extra['response_format']['type']
    assert_equal 'city', req.schema.name
    assert_nil req.with_schema(nil).schema
    assert_empty req.with_schema(nil).extra
  end

  def test_a_legacy_response_format_hash_reads_as_a_schema
    req = R.from_options(model: 'm', messages: [], response_format: { type: :json_schema,
                                                                      json_schema: { name: 'n', schema: SCHEMA } })

    assert_equal 'n', req.schema.name
    assert_nil R.from_options(response_format: { type: 'json_object' }).schema
  end
end

# Message#parsed, and with_schema on Chat and Client, end to end.
class TestStructuredOutputChat < Minitest::Test
  include StructuredOutputFixtures
  include Cosmos::Llm::TestHelper

  # --- Message#parsed ---------------------------------------------------

  def test_parsed_reads_the_reply_text_as_json
    assert_equal({ 'city' => 'Paris' }, Message.assistant('{"city": "Paris"}').parsed)
  end

  def test_parsed_raises_with_the_raw_text
    error = assert_raises(Cosmos::Llm::ParseError) { Message.assistant('Sure! Paris.').parsed }

    assert_equal 'Sure! Paris.', error.raw
    assert_kind_of Cosmos::Llm::InvalidResponseError, error
  end

  # --- Client and Chat --------------------------------------------------

  def anthropic_reply(text)
    { 'id' => 'msg_1', 'type' => 'message', 'role' => 'assistant', 'model' => 'claude-sonnet-4-6',
      'content' => [{ 'type' => 'text', 'text' => text }], 'stop_reason' => 'end_turn',
      'usage' => { 'input_tokens' => 7, 'output_tokens' => 4 } }
  end

  def serve(url, body)
    bodies = []
    stub_request(:post, url).to_return do |req|
      bodies << JSON.parse(req.body)
      { status: 200, body: JSON.generate(body), headers: { 'Content-Type' => 'application/json' } }
    end
    bodies
  end

  def test_chat_with_schema_reaches_anthropic_as_output_config_and_parses
    bodies = serve(ANTHROPIC, anthropic_reply('{"city":"Paris"}'))
    chat = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6', api_key: 'k').with_schema(SCHEMA)

    assert_equal({ 'city' => 'Paris' }, chat.ask('Where is the Louvre?').parsed)
    assert_equal SCHEMA, bodies.first['output_config']['format']['schema']
    refute bodies.first.key?('response_format')
  end

  def test_chat_with_schema_reaches_gemini_as_response_schema
    reply = { 'candidates' => [{ 'content' => { 'role' => 'model', 'parts' => [{ 'text' => '{"city":"Paris"}' }] },
                                 'finishReason' => 'STOP' }] }
    bodies = serve(GEMINI, reply)
    chat = Cosmos::Llm.chat(provider: :google, model: 'gemini-2.5-flash', api_key: 'k').with_schema(SCHEMA)

    assert_equal 'Paris', chat.ask('Where is the Louvre?').parsed['city']
    assert_equal 'application/json', bodies.first['generationConfig']['responseMimeType']
    assert_equal %w[city], bodies.first['generationConfig']['responseSchema']['required']
  end

  def test_chat_schema_sticks_and_survives_to_h
    stub_replies '{"city":"Paris"}', '{"city":"Rome"}'
    sig = Signature.new('FindCity')
    chat = Cosmos::Llm.chat(provider: :scripted).with_schema(sig)
    chat.ask('a')
    Cosmos::Llm::Chat.from_h(JSON.parse(chat.to_json)).ask('b')

    assert_equal [S.coerce(sig)] * 2, scripted_replies.requests.map(&:schema)
  end

  def test_with_schema_nil_removes_it
    stub_replies '{}', 'free text'
    chat = Cosmos::Llm.chat(provider: :scripted).with_schema(SCHEMA)
    chat.ask('a')
    chat.with_schema(nil).ask('b')

    assert_nil scripted_replies.last_request.response_format
    assert_nil chat.settings.schema
  end

  def test_a_response_format_in_params_wins_over_the_schema
    stub_replies '{}'
    chat = Cosmos::Llm.chat(provider: :scripted).with_schema(SCHEMA).with_params(response_format: { type: 'x' })
    chat.ask('a')

    assert_equal({ 'type' => 'x' }, scripted_replies.last_request.response_format)
  end

  def test_client_with_schema_applies_to_the_next_request_only
    bodies = serve(ANTHROPIC, anthropic_reply('{"city":"Paris"}'))
    client = Cosmos::Llm::Client.new(:anthropic, api_key: 'k', model: 'claude-sonnet-4-6')

    reply = client.with_schema(SCHEMA).reply(messages: [Message.user('Where?')])
    client.reply(messages: [Message.user('Again')])

    assert_equal 'Paris', reply.parsed['city']
    assert_equal([true, false], bodies.map { |b| b.key?('output_config') })
  end

  def test_client_reports_whether_the_format_has_structured_output
    assert Cosmos::Llm::Client.new(:anthropic, api_key: 'k').structured_output?
    assert Cosmos::Llm::Client.new(:openai, api_key: 'k').structured_output?
    assert Cosmos::Llm::Client.new(:scripted).structured_output?
    refute Cosmos::Llm::Client.new(:cohere, api_key: 'k').structured_output?
    refute Cosmos::Llm::Client.new.structured_output?
  end
end
