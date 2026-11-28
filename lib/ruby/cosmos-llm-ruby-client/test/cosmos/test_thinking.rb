# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'webmock/minitest'
require 'cosmos/llm/test_helper'
require 'cosmos/llm/protocols/cohere_chat'

# Shared names and fixtures for the reasoning tests.
module ThinkingTestHelpers
  L = Cosmos::Llm
  P = L::Protocols
  R = L::CompletionRequest
  Reasoning = L::Reasoning
  Message = L::Message
  Block = L::Block

  GOLDEN = File.expand_path('../golden/protocols', __dir__)
  RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust/tests/golden', __dir__)
  ANTHROPIC = 'https://api.anthropic.com/v1/messages'
  OPENAI = 'https://api.openai.com/v1/chat/completions'

  def golden(name) = JSON.parse(File.read(File.join(GOLDEN, "#{name}.json")))

  # Compares +actual+ with a golden file; GOLDEN_WRITE=1 rewrites it.
  def assert_golden(name, actual)
    actual = JSON.parse(JSON.generate(actual))
    path = File.join(GOLDEN, "#{name}.json")
    File.write(path, "#{JSON.pretty_generate(actual)}\n") if ENV['GOLDEN_WRITE']

    assert_equal JSON.parse(File.read(path)), actual
  end

  def thinking_request(model) = R.from_h(golden('thinking_request')).with(model: model)

  def info(model, provider) = L.model_info(model, provider: provider)

  def user(text) = Message.user(text)
end

# The Reasoning IR: shape, coercion and the +thinking:+ option.
class TestReasoningIr < Minitest::Test
  include ThinkingTestHelpers

  def test_round_trips_the_rust_reasoning_goldens
    %w[reasoning reasoning_budget].each do |name|
      path = File.join(RUST_GOLDEN, "#{name}.json")
      skip 'Rust goldens not present' unless File.exist?(path)

      json = JSON.parse(File.read(path))

      assert_equal json, Reasoning.from_h(json).to_h
    end
  end

  def test_coerces_plain_values
    assert_nil Reasoning.coerce(nil)
    assert_equal Reasoning.off, Reasoning.coerce(false)
    assert_equal Reasoning.default, Reasoning.coerce(true)
    assert_equal Reasoning.effort(:low), Reasoning.coerce('low')
    assert_equal Reasoning.budget(4096), Reasoning.coerce(4096)
  end

  def test_coerces_keywords
    assert_equal Reasoning.effort(:high, display: :summarized), Reasoning.coerce(effort: :high, display: :summarized)
    assert_equal Reasoning.budget(2000), Reasoning.coerce(budget: 2000)
    assert_equal Reasoning.default(display: :omitted), Reasoning.coerce(display: :omitted)
  end

  def test_rejects_what_it_cannot_read
    assert_raises(ArgumentError) { Reasoning.coerce(:loud) }
    assert_raises(ArgumentError) { Reasoning.coerce(effort: :low, budget: 10) }
    assert_raises(ArgumentError) { Reasoning.coerce(1.5) }
  end

  def test_ruby_only_fields_are_written_only_when_set
    assert_equal({ 'type' => 'effort', 'effort' => 'max', 'display' => 'omitted' },
                 Reasoning.effort(:max, display: :omitted).to_h)
    assert_equal({ 'type' => 'default' }, Reasoning.default.to_h)
  end

  def test_thinking_option_is_the_ir_field
    req = R.from_options(model: 'm', thinking: :high)

    assert_equal Reasoning.effort(:high), req.reasoning
    refute req.extra.key?('thinking')
    assert_equal :high, req.to_params[:thinking].effort
  end

  def test_anthropic_wire_thinking_and_openrouter_reasoning_stay_in_extra
    wire = R.from_options(model: 'm', thinking: { type: 'enabled', budget_tokens: 2048 })

    assert_nil wire.reasoning
    assert_equal({ type: 'enabled', budget_tokens: 2048 }, wire.extra['thinking'])
    assert_equal({ effort: 'low' }, R.from_options(model: 'm', reasoning: { effort: 'low' }).extra['reasoning'])
  end

  def test_inspect_redacts_signatures
    block = Block::Thinking.new(text: 'hmm', signature: 'secret-signature')

    refute_includes block.inspect, 'secret-signature'
    assert_includes block.inspect, '[16 chars redacted]'
    refute_includes Block::RedactedThinking.new(data: 'opaque').inspect, 'opaque'
  end
end

# Fitting a setting to the model registry.
class TestReasoningResolve < Minitest::Test
  include ThinkingTestHelpers

  def test_effort_only_models_get_an_effort
    opus = info('claude-opus-5-5', :anthropic)

    assert_equal Reasoning.effort(:medium), Reasoning.budget(8000).resolve(opus)
    assert_equal Reasoning.effort(:medium), Reasoning.default.resolve(opus)
    assert_equal Reasoning.effort(:high), Reasoning.effort(:xhigh).resolve(info('gpt-5', :openai))
  end

  def test_budget_models_get_a_clamped_budget
    haiku = info('claude-haiku-4-5', :anthropic)

    assert_equal Reasoning.budget(24_576), Reasoning.effort(:high).resolve(haiku)
    assert_equal Reasoning.budget(1024), Reasoning.budget(10).resolve(haiku)
    assert_equal Reasoning.budget(32_768), Reasoning.budget(100_000).resolve(info('gemini-2.5-pro', :google))
  end

  def test_unknown_models_and_off
    assert_equal Reasoning.effort(:medium, display: :summarized), Reasoning.default(display: :summarized).resolve(nil)
    assert_equal Reasoning.budget(5), Reasoning.budget(5).resolve(nil)
    assert_equal Reasoning.off, Reasoning.off.resolve(info('gpt-4o', :openai))
  end

  def test_a_model_known_not_to_reason_fails_before_any_request
    client = L.new(:openai, api_key: 'sk-test')

    error = assert_raises(L::ConfigurationError) do
      client.with_thinking(effort: :high).reply(model: 'gpt-4o', messages: [user('hi')])
    end
    assert_match(/gpt-4o does not support reasoning/, error.message)
    assert_not_requested :post, OPENAI
  end

  def test_reasoning_raises_on_a_protocol_that_cannot_lower_it
    req = R.new(model: 'command-r', reasoning: :high)
    error = assert_raises(L::UnsupportedParameterError) { P::CohereChat.new.check_options!(:chat, req) }

    assert_equal 'reasoning', error.parameter
  end
end

# Lowering per protocol, against golden request bodies.
class TestReasoningGoldens < Minitest::Test
  include ThinkingTestHelpers

  def render(protocol, model, provider) = protocol.render_chat(thinking_request(model), provider: provider)

  def test_anthropic_adaptive
    body = render(P::AnthropicMessages.new, 'claude-opus-5-5', 'anthropic')

    assert_golden 'anthropic_messages_thinking_request', body
    assert_equal({ 'type' => 'adaptive', 'display' => 'summarized' }, body['thinking'])
    assert_equal 'high', body.dig('output_config', 'effort')
    refute body.key?('temperature'), 'sampling is dropped while thinking'
  end

  def test_anthropic_budget_raises_max_tokens
    req = thinking_request('claude-haiku-4-5').with(max_tokens: 1000)
    body = P::AnthropicMessages.new.render_chat(req, provider: 'anthropic')

    assert_golden 'anthropic_messages_thinking_budget_request', body
    assert_equal({ 'type' => 'enabled', 'budget_tokens' => 24_576 }, body['thinking'])
    assert_equal 24_576 + 1024, body['max_tokens']
  end

  def test_chat_completions
    body = render(P::ChatCompletions.new, 'gpt-5', 'openai')

    assert_golden 'chat_completions_thinking_request', body
    assert_equal 'high', body['reasoning_effort']
    assert(body['messages'].none? { |m| m.key?('reasoning_details') })
  end

  def test_openrouter
    body = render(P::ChatCompletions.new(reasoning: :openrouter), 'anthropic/claude-opus-5-5', 'openrouter')

    assert_golden 'openrouter_thinking_request', body
    assert_equal({ 'effort' => 'high' }, body['reasoning'])
    assert_equal [{ 'type' => 'reasoning.text', 'text' => 'Use the calculator.', 'signature' => 'sig-1' }],
                 body['messages'][2]['reasoning_details']
  end

  def test_gemini
    body = render(P::Gemini.new, 'gemini-3-pro-preview', 'google')

    assert_golden 'gemini_thinking_request', body
    assert_equal({ thinkingLevel: 'high', includeThoughts: true }, body[:generationConfig][:thinkingConfig])
    assert_equal 'sig-1', body[:contents][1]['parts'][0]['thoughtSignature']
  end
end

# Lowering details: precedence, display, off, model detection.
class TestReasoningLowering < Minitest::Test
  include ThinkingTestHelpers

  def test_gemini_2_takes_a_budget_and_omitted_display_hides_thoughts
    req = R.new(model: 'gemini-2.5-flash', messages: [user('hi')], reasoning: Reasoning.effort(:low, display: :omitted))

    assert_equal({ thinkingBudget: 2048 }, P::Gemini.new.render_chat(req)[:generationConfig][:thinkingConfig])
  end

  def test_extra_fields_win_over_the_lowered_ones
    req = R.from_options(model: 'claude-opus-5-5', messages: [user('hi')], thinking: :high,
                         output_config: { 'effort' => 'max' })

    assert_equal 'max', P::AnthropicMessages.new.render_chat(req).dig('output_config', 'effort')

    req = R.from_options(model: 'gpt-5', messages: [user('hi')], thinking: :high, reasoning_effort: 'low')

    assert_equal 'low', P::ChatCompletions.new.render_chat(req, provider: 'openai')['reasoning_effort']
  end

  def test_effort_and_a_schema_share_output_config
    req = R.new(model: 'claude-opus-5-5', messages: [user('hi')], reasoning: :low).with_schema({ 'type' => 'object' })
    config = P::AnthropicMessages.new.render_chat(req)['output_config']

    assert_equal 'low', config['effort']
    assert_equal 'json_schema', config.dig('format', 'type')
  end

  def test_off_sends_nothing
    req = R.new(model: 'claude-opus-5-5', messages: [user('hi')], temperature: 0.2, reasoning: :off)
    body = P::AnthropicMessages.new.render_chat(req)

    refute body.key?('thinking')
    assert_in_delta 0.2, body['temperature']
  end

  def test_adaptive_detection_reads_claude_versions
    adaptive = P::AnthropicRequest.method(:adaptive?)

    assert(%w[claude-sonnet-4-6 claude-fable-5-2 anthropic/claude-opus-5-5 claude-next].all? { |m| adaptive.call(m) })
    refute(%w[claude-sonnet-4-5-20250929 claude-opus-4-20250514 claude-3-7-sonnet-latest].any? { |m| adaptive.call(m) })
  end

  def test_openrouter_omitted_display_excludes_reasoning
    out = P::ChatCompletions.openrouter_reasoning(Reasoning.budget(3000, display: :omitted))

    assert_equal({ 'max_tokens' => 3000, 'exclude' => true }, out)
  end
end

# Reading thinking back: OpenRouter details, Gemini signatures.
class TestThinkingParse < Minitest::Test
  include ThinkingTestHelpers

  DETAILS = [{ 'type' => 'reasoning.text', 'text' => 'plan', 'signature' => 'sg' },
             { 'type' => 'reasoning.encrypted', 'data' => 'blob' }].freeze

  def openrouter_body
    message = { 'role' => 'assistant', 'content' => 'answer', 'reasoning' => 'plain', 'reasoning_details' => DETAILS }
    { 'model' => 'anthropic/claude-opus-5-5', 'choices' => [{ 'finish_reason' => 'stop', 'message' => message }] }
  end

  def test_openrouter_reasoning_details_become_replayable_blocks
    msg = P::ChatCompletions.parse(openrouter_body, provider: 'openrouter')

    assert_equal(%w[thinking redacted_thinking text], msg.content.map { |b| b.to_h['type'] })
    req = R.new(model: 'anthropic/claude-opus-5-5', messages: [user('q'), msg])
    wire = P::ChatCompletions.new(reasoning: :openrouter).render_chat(req, provider: 'openrouter')

    assert_equal DETAILS, wire['messages'][1]['reasoning_details']
  end

  def detail_event(detail, **delta) = { 'choices' => [{ 'delta' => { 'reasoning_details' => [detail], **delta } }] }

  # Feeds events through a protocol's stream parser into an accumulator.
  def accumulate(protocol, events)
    state = protocol.stream_state
    acc = L::StreamAccumulator.new
    events.each { |e| protocol.parse_stream_event(e, state).each { |c| acc.push(c) } }
    acc
  end

  def test_openrouter_streamed_details_accumulate
    events = [detail_event({ 'type' => 'reasoning.text', 'text' => 'pl' }, 'reasoning' => 'pl'),
              detail_event({ 'type' => 'reasoning.text', 'text' => 'an', 'signature' => 'sg' }, 'content' => 'answer')]
    acc = accumulate(P::ChatCompletions.new(reasoning: :openrouter), events)

    assert_equal([%w[plan sg], ['answer', nil]], acc.blocks.map { |b| b.to_h.values_at('text', 'signature') })
  end

  def gemini_body
    parts = [{ 'text' => 'Thinking it over.', 'thought' => true },
             { 'functionCall' => { 'name' => 'calc', 'args' => { 'expr' => '3*3' } }, 'thoughtSignature' => 'gsig' }]
    { 'modelVersion' => 'gemini-3-pro-preview',
      'candidates' => [{ 'finishReason' => 'STOP', 'content' => { 'role' => 'model', 'parts' => parts } }] }
  end

  def test_gemini_signatures_on_calls_are_kept
    msg = P::Gemini.parse(gemini_body)

    assert_equal ['Thinking it over.', ''], msg.content.grep(Block::Thinking).map(&:text)
    assert_equal 'gsig', msg.content[1].signature
    assert_equal 'Thinking it over.', msg.thinking
  end

  def test_gemini_signatures_are_replayed_on_the_call
    req = R.new(model: 'gemini-3-pro-preview', messages: [user('3*3?'), P::Gemini.parse(gemini_body)])
    parts = P::Gemini.new.render_chat(req)[:contents][1]['parts']

    assert_equal [{ 'functionCall' => { 'name' => 'calc', 'args' => { 'expr' => '3*3' } },
                    'thoughtSignature' => 'gsig' }], parts
  end

  def test_gemini_streamed_signature_matches_the_parse
    acc = accumulate(P::Gemini.new, [gemini_body])
    without_ids = ->(msg) { msg.content.map { |b| b.to_h.except('id') } }

    assert_equal without_ids[P::Gemini.parse(gemini_body)],
                 without_ids[acc.to_message(provider: 'google', model: 'gemini-3-pro-preview')]
  end

  def test_gemini_legacy_text_leaves_thoughts_out
    body = gemini_body
    body['candidates'][0]['content']['parts'] << { 'text' => 'Nine.' }
    response = P::Gemini.new.wrap_chat(body)

    assert_equal 'Nine.', response.text
    assert_equal 'Nine.', response.choices.first.to_s
  end
end
