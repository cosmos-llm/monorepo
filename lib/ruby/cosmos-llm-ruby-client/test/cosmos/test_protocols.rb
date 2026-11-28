# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'cosmos/llm/protocols/cohere_chat'

# Golden wire fixtures per protocol: render_chat for a standard request, and
# parse_chat for a recorded-style response. Plus the shared protocol rules:
# rejected options raise, and a missing seam names the protocol.
class TestProtocols < Minitest::Test
  P = Cosmos::Llm::Protocols
  R = Cosmos::Llm::CompletionRequest

  GOLDEN = File.expand_path('../golden/protocols', __dir__)

  CASES = {
    'chat_completions' => [P::ChatCompletions, 'gpt-4o', 'openai'],
    'anthropic_messages' => [P::AnthropicMessages, 'claude-sonnet-4-5', 'anthropic'],
    'gemini' => [P::Gemini, 'gemini-2.5-flash', 'google']
  }.freeze

  def golden(name)
    JSON.parse(File.read(File.join(GOLDEN, "#{name}.json")))
  end

  def request(model)
    R.from_h(golden('request')).with(model: model)
  end

  def as_json(value) = JSON.parse(JSON.generate(value))

  CASES.each do |name, (klass, model, provider)|
    define_method("test_#{name}_renders_the_standard_request") do
      assert_equal golden("#{name}_request"), as_json(klass.new.render_chat(request(model), provider: provider))
    end

    define_method("test_#{name}_parses_a_response") do
      message = klass.new.parse_chat(golden("#{name}_response"), provider: provider)
      hash = message.to_h
      hash['content'].each { |b| b.delete('id') }

      assert_equal golden("#{name}_message"), hash
      message.tool_calls.each do |call|
        refute_nil call.id, 'tool calls get our own id'
        refute_equal call.provider_id, call.id
      end
    end

    define_method("test_#{name}_wraps_a_response_for_legacy_readers") do
      response = klass.new.wrap_chat(golden("#{name}_response"), provider: provider)

      # Gemini's legacy reader has always joined thought parts in too; the
      # Message keeps them apart.
      assert response.text.end_with?('Checking.')
      assert response.tool_use?
      assert_equal([{ 'expr' => '3*3' }], response.tool_calls.map { |c| c['input'] })
      assert_equal 'Checking.', response.to_message.text
    end
  end

  # --- chat completions specifics ---------------------------------------

  def test_chat_completions_passes_legacy_hashes_and_unknown_options_through
    req = R.from_options(model: 'gpt-4o', messages: [{ role: 'user', content: 'hi' }], response_format: { type: 'x' })
    body = P::ChatCompletions.new.render_chat(req, provider: 'openai')

    assert_equal [{ role: 'user', content: 'hi' }], body['messages']
    assert_equal({ type: 'x' }, body['response_format'])
  end

  def test_chat_completions_stream_sets_stream_and_a_float_temperature
    body = P::ChatCompletions.new.render_chat(R.new(model: 'm', temperature: 1), provider: 'openai', stream: true)

    assert body['stream']
    assert_kind_of Float, body['temperature']
  end

  def test_chat_completions_stream_event_without_choices_keeps_usage
    event = P::ChatCompletions.new.wrap_stream_event('choices' => [], 'usage' => { 'total_tokens' => 3 })

    assert_nil event.choices
    assert_equal '', event.to_s
    assert_equal 3, event.usage['total_tokens']
  end

  def test_chat_completions_response_records_the_provider_it_was_made_with
    response = P::ChatCompletions.new.wrap_chat(golden('chat_completions_response'), provider: 'groq')

    assert_equal 'groq', response.to_message.meta[:provider]
  end

  def test_chat_completions_parses_the_model_list
    assert_equal %w[a b], P::ChatCompletions.new.parse_models('data' => [{ 'id' => 'a' }, { 'id' => 'b' }])
  end

  # --- anthropic specifics ----------------------------------------------

  def test_anthropic_defaults_max_tokens_and_hoists_a_legacy_system_hash
    req = R.from_options(model: 'c', messages: [{ role: 'system', content: 'Sys' }, { role: 'user', content: 'hi' }])
    body = P::AnthropicMessages.new.render_chat(req, stream: true)

    assert_equal 1024, body['max_tokens']
    assert_equal 'Sys', body['system']
    assert_equal [{ role: 'user', content: 'hi' }], body['messages']
    assert body['stream']
  end

  # --- gemini specifics -------------------------------------------------

  def test_gemini_names_the_model_and_stream_endpoints
    proto = P::Gemini.new

    assert_equal '/v1beta/models/g:generateContent', proto.chat_path('g')
    assert_equal '/v1beta/models/g:streamGenerateContent', proto.chat_path('g', stream: true)
    assert_equal({ 'alt' => 'sse' }, proto.chat_query(stream: true))
  end

  def test_gemini_translates_legacy_anthropic_tool_blocks
    req = R.from_options(model: 'g', messages: [
                           { role: 'assistant', content: [{ type: 'tool_use', name: 'calc', input: { 'a' => 1 } }] },
                           { role: 'user',
                             content: [{ type: 'tool_result', tool_use_id: 'calc', content: { 'v' => 2 } }] }
                         ])
    contents = as_json(P::Gemini.new.render_chat(req))['contents']

    assert_equal({ 'name' => 'calc', 'args' => { 'a' => 1 } }, contents[0]['parts'][0]['functionCall'])
    assert_equal '{"v":2}', contents[1]['parts'][0]['functionResponse']['response']['result']
  end

  # --- shared rules -----------------------------------------------------

  # A tool round followed by a user message (the tool loop's reminder).
  def round_then_user
    m = Cosmos::Llm::Message
    b = Cosmos::Llm::Block
    [m.user('go'), m.assistant([b::ToolUse.new(id: 'c1', name: 'run', input: {})]),
     m.tool_result('c1', 'failed', is_error: true), m.user('<system-reminder>stop</system-reminder>')]
  end

  def test_anthropic_folds_a_user_message_after_results_into_their_turn
    wire = P::AnthropicMessages.render(round_then_user)['messages']

    assert_equal(%w[user assistant user], wire.map { |w| w['role'] })
    assert_equal [{ 'type' => 'tool_result', 'tool_use_id' => 'c1', 'content' => 'failed', 'is_error' => true },
                  { 'type' => 'text', 'text' => '<system-reminder>stop</system-reminder>' }],
                 wire.last['content']
  end

  def test_gemini_folds_a_user_message_after_responses_into_their_turn
    contents = P::Gemini.render(round_then_user)['contents']

    assert_equal(%w[user model user], contents.map { |c| c['role'] })
    assert_equal [{ 'functionResponse' => { 'name' => 'run', 'response' => { 'result' => 'failed' } } },
                  { 'text' => '<system-reminder>stop</system-reminder>' }],
                 contents.last['parts']
  end

  def test_chat_completions_keeps_a_user_message_after_tool_messages
    wire = P::ChatCompletions.render(round_then_user)

    assert_equal(%w[user assistant tool user], wire.map { |w| w['role'] })
  end

  def test_rejected_options_raise_with_the_option_name
    req = R.from_options(model: 'g', messages: [{ role: 'user', content: 'hi' }], tool_choice: 'auto')
    error = assert_raises(Cosmos::Llm::UnsupportedParameterError) do
      P::Gemini.new.check_options!(:chat, req, provider: 'google')
    end

    assert_equal 'tool_choice', error.parameter
    assert_match(/google chat does not accept tool_choice/, error.message)
    assert_kind_of Cosmos::Llm::InvalidRequestError, error
  end

  def test_reasoning_raises_on_a_protocol_that_cannot_lower_it
    error = assert_raises(Cosmos::Llm::UnsupportedParameterError) do
      P::CohereChat.new.check_options!(:chat, R.new(model: 'm', reasoning: { 'type' => 'budget', 'tokens' => 10 }))
    end

    assert_equal 'reasoning', error.parameter
    assert_nil P::CohereChat.new.check_options!(:chat, R.new(model: 'm', reasoning: :off))
    assert_nil P::CohereChat.new.check_options!(:chat, R.new(model: 'm', cache_tools: :ephemeral))
  end

  def test_accepted_options_pass_the_check
    req = R.from_options(model: 'm', stop: ['x'], tool_choice: 'auto', reasoning: { effort: 'high' })

    assert_nil P::ChatCompletions.new.check_options!(:chat, req)
  end

  def test_a_missing_seam_names_the_protocol_and_operation
    error = assert_raises(NotImplementedError) { P::AnthropicMessages.new.render_embed(model: 'm', input: 'x') }

    assert_match(/Anthropic Messages does not support embed/, error.message)
  end

  def test_error_messages_read_parsed_and_string_bodies
    proto = P::ChatCompletions.new
    hash = Struct.new(:status, :body).new(401, { 'error' => { 'message' => 'bad key' } })
    text = Struct.new(:status, :body).new(500, '{"error":{"message":"down"}}')

    assert_equal '401 Error: bad key', proto.error_message(hash)
    assert_equal '500 Error: down', proto.error_message(text)
    assert_equal '400 Error: nope',
                 P::CohereChat.new.error_message(Struct.new(:status, :body).new(400, { 'message' => 'nope' }))
  end

  def test_wire_names_still_resolve
    assert_same P::ChatCompletions, Cosmos::Llm::Wire::ChatCompletions
    assert_same P::AnthropicMessages, Cosmos::Llm::Wire::Anthropic
    assert_same P::Gemini, Cosmos::Llm::Wire::Gemini
  end
end
