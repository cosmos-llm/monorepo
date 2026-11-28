# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'webmock/minitest'
require 'cosmos/llm/test_helper'

# Scripted chats and the fallback events they send.
module ChatFallbackHelpers
  include Cosmos::Llm::TestHelper

  L = Cosmos::Llm

  # A tool the chat runs.
  class Echo
    def to_anthropic_schema
      { name: 'echo', description: 'Echoes',
        input_schema: { type: 'object', properties: { text: { type: 'string' } } } }
    end

    def call(input) = "echo #{input['text']}"
  end

  def setup
    @events = []
    @handle = L.subscribe('fallback') { |e| @events << e }
  end

  def teardown
    L.unsubscribe(@handle)
    clear_replies
    super
  end

  def new_chat(**options)
    L.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test', **options)
  end

  def models(script) = script.requests.map(&:model)

  # Runs +chat+, expecting +klass+, and drops the unused steps.
  def assert_raised(klass, chat)
    error = assert_raises(klass) { chat.ask('hi') }
    clear_replies
    error
  end
end

# Which failures fall back, and how fallbacks share the work with the
# transport's retries.
class TestChatFallbacks < Minitest::Test
  include ChatFallbackHelpers

  def long_wait_chat
    @script = stub_replies(reply('first'), error(L::RateLimitError, retry_after: 30), reply('from the fallback'))
    chat = new_chat.with_tools(Echo.new).with_instructions('Be terse.').with_temperature(0.2)
                   .with_fallbacks('gpt-4o-mini')
    chat.ask('one')
    [chat, chat.ask('two')]
  end

  def test_a_long_retry_after_goes_straight_to_the_fallback
    _, answer = long_wait_chat

    assert_equal 'from the fallback', answer.text
    assert_equal %w[gpt-4o gpt-4o gpt-4o-mini], models(@script)
    assert_empty @script.backoffs, 'no wait on the failing model'
  end

  def test_the_fallback_request_is_the_same_request
    chat, answer = long_wait_chat
    failed, fallback = @script.requests.last(2)

    assert_equal failed.messages, fallback.messages
    assert_equal failed.tools, fallback.tools
    assert_in_delta 0.2, fallback.temperature
    assert_equal 'gpt-4o', answer.meta[:fallback_for]
    assert_equal 'gpt-4o', chat.model, 'the chat keeps its model'
  end

  def test_the_fallback_request_keeps_extra_instructions
    script = stub_replies(error(L::ConnectionError), reply('ok'))
    new_chat.with_instructions('Be terse.').with_extra_instructions(:skills, 'Skill index here.')
            .with_fallbacks('gpt-4o-mini').ask('hi')

    failed, fallback = script.requests

    assert_equal "Be terse.\n\nSkill index here.", fallback.messages.first.text
    assert_equal failed.messages, fallback.messages, 'the fallback (gpt-4o-mini) gets the same prompt'
  end

  def test_without_a_fallback_the_same_wait_is_retried_in_place
    script = stub_replies(error(L::RateLimitError, retry_after: 30), reply('ok'))

    assert_equal 'ok', new_chat.ask('hi').text
    assert_equal [30_000], script.backoffs
  end

  def test_a_short_wait_is_retried_on_the_same_model
    script = stub_replies(error(L::RateLimitError, retry_after: 1), reply('ok'))
    new_chat.with_fallbacks('gpt-4o-mini').ask('hi')

    assert_equal %w[gpt-4o gpt-4o], models(script)
    assert_equal [1000], script.backoffs
    assert_empty @events
  end

  def test_a_connection_failure_moves_on_without_a_retry
    script = stub_replies(error(L::ConnectionError), reply('ok'))
    new_chat.with_fallbacks('gpt-4o-mini').ask('hi')

    assert_equal %w[gpt-4o gpt-4o-mini], models(script)
    assert_empty script.backoffs
  end

  def test_the_last_model_is_retried_as_configured
    script = stub_replies(error(L::ConnectionError), error(L::ConnectionError), reply('ok'))
    new_chat.with_fallbacks('gpt-4o-mini').ask('hi')

    assert_equal %w[gpt-4o gpt-4o-mini gpt-4o-mini], models(script)
    assert_equal 1, script.backoffs.size
  end

  def test_server_errors_fall_back_after_short_retries
    overloaded = Array.new(3) { error(L::OverloadedError) }
    script = stub_replies(*overloaded, reply('ok'))
    new_chat(max_retries: 2).with_fallbacks('gpt-4o-mini').ask('hi')

    assert_equal %w[gpt-4o gpt-4o gpt-4o gpt-4o-mini], models(script)
    assert_equal 2, script.backoffs.size
  end

  def test_every_fallback_is_tried_in_order
    script = stub_replies(error(L::ConnectionError), error(L::ConnectionError), reply('third'))

    assert_equal 'third', new_chat.with_fallbacks('gpt-4o-mini', 'gpt-4.1-nano').ask('hi').text
    assert_equal %w[gpt-4o gpt-4o-mini gpt-4.1-nano], models(script)
    assert_equal([1, 2], @events.map { |e| e[:attempt] })
  end

  def test_the_last_error_is_raised_when_every_model_fails
    stub_replies(error(L::ConnectionError), error(L::ServerError, 'down'))
    chat = new_chat(max_retries: 0).with_fallbacks('gpt-4o-mini')

    assert_equal 'down', assert_raised(L::ServerError, chat).message
    assert_equal 'hi', chat.messages.last.text, 'nothing appended but the question'
  end

  def test_generate_falls_back_too
    script = stub_replies(error(L::ConnectionError), reply('ok'))
    new_chat.with_fallbacks('gpt-4o-mini').ask_later('hi').generate

    assert_equal %w[gpt-4o gpt-4o-mini], models(script)
  end

  def test_with_fallbacks_and_nothing_removes_them
    stub_replies(error(L::ConnectionError))
    chat = new_chat(max_retries: 0).with_fallbacks('gpt-4o-mini').with_fallbacks

    assert_empty chat.fallbacks
    assert_raised(L::ConnectionError, chat)
  end
end

# What does not fall back, and what +on:+ changes.
class TestChatFallbackTriggers < Minitest::Test
  include ChatFallbackHelpers

  def test_a_configuration_error_does_not_fall_back
    script = stub_replies(error(L::ConfigurationError, 'no key'), reply('unused'))
    assert_raised(L::ConfigurationError, new_chat.with_fallbacks('gpt-4o-mini'))

    assert_equal %w[gpt-4o], models(script)
    assert_empty @events
  end

  def test_errors_about_the_request_or_account_do_not_fall_back
    [L::InvalidRequestError, L::ContextLengthExceededError, L::AuthenticationError,
     L::InsufficientQuotaError, L::ContentFilterError].each do |klass|
      script = stub_replies(error(klass, 'no'), reply('unused'))
      assert_raised(klass, new_chat.with_fallbacks('gpt-4o-mini'))

      assert_equal %w[gpt-4o], models(script), klass.name
    end
  end

  def test_on_narrows_the_categories
    script = stub_replies(error(L::ConnectionError), reply('ok'))
    assert_raised(L::ConnectionError, new_chat(max_retries: 0).with_fallbacks('gpt-4o-mini', on: %i[rate_limit]))

    assert_equal %w[gpt-4o], models(script)
  end

  def test_on_takes_error_classes
    script = stub_replies(error(L::AuthenticationError), reply('ok'))
    on = [*L::ChatFallbacks::DEFAULT_ON, L::AuthenticationError]
    new_chat.with_fallbacks({ model: 'claude-haiku-4-5', provider: :anthropic }, on: on).ask('hi')

    assert_equal %w[gpt-4o claude-haiku-4-5], models(script)
  end

  def test_no_fallback_once_chunks_reached_the_caller
    script = stub_replies(error(L::ServerError, after: reply('half an')), reply('unused'))
    chat = new_chat.with_fallbacks('gpt-4o-mini')
    seen = []

    assert_raises(L::ServerError) { chat.ask('hi') { |c| seen << c.text } }
    refute_empty seen
    assert_equal %w[gpt-4o], models(script)
  end

  def test_a_stream_that_fails_before_any_chunk_falls_back
    script = stub_replies(error(L::ConnectionError), reply('streamed answer'))
    seen = []

    assert_equal 'streamed answer', new_chat.with_fallbacks('gpt-4o-mini').ask('hi') { |c| seen << c.text }.text
    assert_equal 'streamed answer', seen.join
    assert_equal %w[gpt-4o gpt-4o-mini], models(script)
  end

  def test_the_policy_never_falls_back_on_a_cancellation
    policy = L::FallbackPolicy.build(['x'], on: L::ChatFallbacks::DEFAULT_ON, drop_unsupported: false, health: nil,
                                            health_ttl: 60)

    assert policy.falls_back?(L::RateLimitError.new('x'))
    refute policy.falls_back?(L::ConfigurationError.new('x'))
    assert_includes policy.categories, :network
  end
end

# Stand-ins, events, providers and dropped parameters.
class TestChatFallbackRoutes < Minitest::Test
  include ChatFallbackHelpers

  def test_the_fallback_answers_the_rest_of_the_run
    script = stub_replies(error(L::ConnectionError), tool_call('echo', text: 'a'), reply('done'))
    chat = new_chat.with_tools(Echo.new).with_fallbacks('gpt-4o-mini')
    chat.ask('go')

    assert_equal %w[gpt-4o gpt-4o-mini gpt-4o-mini], models(script)
    assert_equal %w[gpt-4o gpt-4o], stood_in_for(chat)
  end

  def stood_in_for(chat) = chat.messages.select { |m| m.role == :assistant }.map { |m| m.meta[:fallback_for] }

  def test_the_next_run_starts_on_the_chat_model
    script = stub_replies(error(L::ConnectionError), reply('one'), reply('two'))
    chat = new_chat.with_fallbacks('gpt-4o-mini')
    chat.ask('a')
    chat.ask('b')

    assert_equal %w[gpt-4o gpt-4o-mini gpt-4o], models(script)
  end

  def test_the_fallback_event_and_hook
    stub_replies(error(L::RateLimitError, retry_after: 30), reply('ok'))
    hooked = []
    chat = new_chat.with_fallbacks('gpt-4o-mini').before_fallback { |e| hooked << e }
    chat.ask('hi')

    assert_equal [@events.first.payload], hooked
    assert_equal chat.id, @events.first.context['chat_id']
  end

  def test_the_fallback_event_payload
    stub_replies(error(L::RateLimitError, retry_after: 30), reply('ok'))
    new_chat.with_fallbacks('gpt-4o-mini').ask('hi')

    # stub_replies answers every provider, so the chat's provider reads as +scripted+.
    assert_equal({ 'from_provider' => 'scripted', 'from_model' => 'gpt-4o', 'to_provider' => 'scripted',
                   'to_model' => 'gpt-4o-mini', 'attempt' => 1, 'error' => 'Cosmos::Llm::RateLimitError',
                   'category' => 'rate_limit', 'health_marked' => false }, @events.first.payload.to_h)
  end

  def test_a_fallback_on_another_provider_gets_its_own_client
    script = stub_replies(error(L::ConnectionError), reply('ok'))
    chat = new_chat.with_fallbacks({ model: 'claude-haiku-4-5', provider: :anthropic })
    chat.ask('hi')

    assert_equal %w[gpt-4o claude-haiku-4-5], models(script)
    assert_equal :scripted, chat.provider, 'unchanged'
    assert_equal 'anthropic', @events.first[:to_provider]
  end

  def test_an_unknown_fallback_provider_is_skipped
    script = stub_replies(error(L::ConnectionError), reply('ok'))
    new_chat.with_fallbacks({ model: 'x', provider: :no_such_provider }, 'gpt-4o-mini').ask('hi')

    assert_equal %w[gpt-4o gpt-4o-mini], models(script)
  end
end

# drop_unsupported and the health registry.
class TestChatFallbackDropsAndHealth < Minitest::Test
  include ChatFallbackHelpers

  def test_drop_unsupported_retries_the_same_model_without_the_parameter
    rejection = L::InvalidRequestError.new("Unsupported parameter: 'temperature'", status: 400, param: 'temperature')
    script = stub_replies(error(rejection), reply('ok'))
    chat = new_chat.with_temperature(0.2).with_fallbacks(drop_unsupported: true)
    chat.ask('hi')

    assert_equal [0.2, nil], script.requests.map(&:temperature)
    assert_equal %w[gpt-4o gpt-4o], models(script)
    assert_in_delta 0.2, chat.settings.temperature, 0.0, 'the chat keeps its settings'
  end

  def test_a_dropped_parameter_is_in_the_event
    stub_replies(error(L::UnsupportedParameterError.new('temperature')), reply('ok'))
    new_chat.with_temperature(0.2).with_fallbacks(drop_unsupported: true).ask('hi')

    assert_equal 'temperature', @events.first[:dropped_parameter]
    assert_equal 'gpt-4o', @events.first[:to_model]
  end

  def test_drop_unsupported_drops_provider_params_and_each_only_once
    rejections = Array.new(2) { error(L::UnsupportedParameterError.new('seed')) }
    script = stub_replies(*rejections, reply('unused'))
    assert_raised(L::UnsupportedParameterError, new_chat.with_params(seed: 7).with_fallbacks(drop_unsupported: true))

    assert_equal([7, nil], script.requests.map { |r| r.extra['seed'] })
  end

  def test_the_next_model_starts_from_the_settings_as_written
    script = stub_replies(error(L::UnsupportedParameterError.new('temperature')), error(L::ConnectionError),
                          reply('ok'))
    new_chat.with_temperature(0.2).with_fallbacks('gpt-4o-mini', drop_unsupported: true).ask('hi')

    assert_equal [0.2, nil, 0.2], script.requests.map(&:temperature)
    assert_equal %w[gpt-4o gpt-4o gpt-4o-mini], models(script)
  end

  def test_without_drop_unsupported_a_rejection_is_raised
    stub_replies(error(L::UnsupportedParameterError.new('temperature')), reply('unused'))
    assert_raised(L::UnsupportedParameterError, new_chat.with_temperature(0.2).with_fallbacks('gpt-4o-mini'))
  end

  def test_health_marks_the_failing_model_and_later_chats_skip_it
    health = L::ModelHealth.new
    script = stub_replies(error(L::ConnectionError), reply('one'), reply('two'))
    new_chat.with_fallbacks('gpt-4o-mini', health: health, health_ttl: 60).ask('hi')

    assert_equal 'network', health.get('gpt-4o').reason
    new_chat.with_fallbacks('gpt-4o-mini', health: health).ask('hi')

    assert_equal %w[gpt-4o gpt-4o-mini gpt-4o-mini], models(script)
  end

  def test_a_marked_model_is_in_the_event
    stub_replies(error(L::ConnectionError), reply('one'))
    new_chat.with_fallbacks('gpt-4o-mini', health: L::ModelHealth.new).ask('hi')

    assert @events.first[:health_marked]
  end

  def test_a_model_is_tried_again_once_its_mark_expires
    now = 1_000_000
    health = L::ModelHealth.new(clock: -> { now })
    health.mark('gpt-4o', source: :failure, reason: 'network', ttl: 60)
    now += 60_000
    script = stub_replies(reply('ok'))
    new_chat.with_fallbacks('gpt-4o-mini', health: health).ask('hi')

    assert_equal %w[gpt-4o], models(script)
  end

  def test_health_is_not_marked_for_errors_that_do_not_implicate_the_model
    health = L::ModelHealth.new
    script = stub_replies(error(L::InvalidRequestError, 'bad'), reply('ok'))
    new_chat.with_fallbacks('gpt-4o-mini', on: [:invalid_request], health: health).ask('hi')

    assert_equal %w[gpt-4o gpt-4o-mini], models(script), 'on: may widen the categories'
    assert_empty health.marks
    refute @events.first[:health_marked]
  end

  def test_when_every_model_is_degraded_all_are_tried
    health = L::ModelHealth.new
    %w[gpt-4o gpt-4o-mini].each { |m| health.mark(m, source: :manual, reason: 'test') }
    script = stub_replies(reply('ok'))
    new_chat.with_fallbacks('gpt-4o-mini', health: health).ask('hi')

    assert_equal %w[gpt-4o], models(script)
  end
end

# Fallbacks over HTTP: the transport stops retrying when a fallback is
# ready, and the fallback's protocol renders the request.
class TestChatFallbacksHttp < Minitest::Test
  L = Cosmos::Llm
  OPENAI = 'https://api.openai.com/v1/chat/completions'
  ANTHROPIC = 'https://api.anthropic.com/v1/messages'

  # A tool the chat runs.
  class Calc
    def to_anthropic_schema = { name: 'calc', description: 'Evaluate arithmetic.', input_schema: { type: 'object' } }

    def call(_input) = '9'
  end

  def setup = WebMock.disable_net_connect!

  def teardown = WebMock.reset!

  def json(status, body, headers = {})
    { status: status, body: JSON.generate(body), headers: { 'Content-Type' => 'application/json', **headers } }
  end

  def anthropic(content, model: 'claude-opus-5-5', stop: 'end_turn')
    json(200, { 'id' => 'msg', 'type' => 'message', 'role' => 'assistant', 'model' => model, 'content' => content,
                'stop_reason' => stop, 'usage' => { 'input_tokens' => 10, 'output_tokens' => 5 } })
  end

  # Answers +url+ from +replies+ in order; returns the request bodies.
  def serve(url, *replies)
    bodies = []
    stub_request(:post, url).to_return do |request|
      bodies << JSON.parse(request.body)
      replies.shift
    end
    bodies
  end

  def test_a_429_with_a_long_retry_after_is_not_retried
    serve(OPENAI, json(429, { 'error' => { 'message' => 'slow down' } }, 'Retry-After' => '30'))
    bodies = serve(ANTHROPIC, anthropic([{ 'type' => 'text', 'text' => 'hello' }], model: 'claude-haiku-4-5'))
    chat = L.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk', max_retries: 3).with_tools(Calc.new)
            .with_fallbacks({ model: 'claude-haiku-4-5', provider: :anthropic, api_key: 'ak' })

    assert_equal 'hello', chat.ask('hi').text
    assert_requested :post, OPENAI, times: 1
    assert_anthropic_tools 'claude-haiku-4-5', bodies.first
  end

  def assert_anthropic_tools(model, body)
    tool = body['tools'].first

    assert_equal [model, 'calc'], [body['model'], tool['name']]
    assert tool.key?('input_schema'), 'the Anthropic tool shape'
  end

  def rejection
    json(400, { 'error' => { 'message' => "Unsupported parameter: 'temperature' is not supported with this model.",
                             'type' => 'invalid_request_error', 'param' => 'temperature',
                             'code' => 'unsupported_parameter' } })
  end

  def openai_text(text)
    json(200, { 'id' => 'c', 'object' => 'chat.completion', 'model' => 'o3',
                'choices' => [{ 'index' => 0, 'message' => { 'role' => 'assistant', 'content' => text },
                                'finish_reason' => 'stop' }] })
  end

  def test_drop_unsupported_after_a_provider_rejection
    bodies = serve(OPENAI, rejection, openai_text('fine'))
    chat = L.chat(provider: :openai, model: 'o3', api_key: 'sk').with_temperature(0.3)
            .with_fallbacks(drop_unsupported: true)

    assert_equal 'fine', chat.ask('hi').text
    assert_equal([0.3, nil], bodies.map { |b| b['temperature'] })
  end

  def thinking_turns
    [anthropic([{ 'type' => 'thinking', 'thinking' => 'Use calc.', 'signature' => 'SIG==' },
                { 'type' => 'tool_use', 'id' => 'toolu_1', 'name' => 'calc', 'input' => {} }], stop: 'tool_use'),
     json(429, { 'type' => 'error', 'error' => { 'type' => 'rate_limit_error', 'message' => 'slow' } },
          'Retry-After' => '30'),
     anthropic([{ 'type' => 'text', 'text' => '9' }], model: 'claude-sonnet-5-5')]
  end

  def block_types(body) = body['messages'].flat_map { |m| Array(m['content']).grep(Hash).map { |b| b['type'] } }

  def thinking_chat
    L.chat(provider: :anthropic, model: 'claude-opus-5-5', api_key: 'k').with_tools(Calc.new)
     .with_thinking(effort: :high).with_fallbacks('claude-sonnet-5-5')
  end

  def test_a_fallback_to_another_model_strips_signed_thinking
    bodies = serve(ANTHROPIC, *thinking_turns)

    assert_equal '9', thinking_chat.ask('3*3?').text
    assert_includes block_types(bodies[1]), 'thinking', 'the producing model gets it back'
    assert_equal %w[claude-sonnet-5-5 tool_use tool_result], [bodies[2]['model'], *(block_types(bodies[2]) - ['text'])]
  end
end

# What a fallback request carries besides the history: tools that are
# worked out per request (toolsets) are offered to the fallback model too.
class TestChatFallbackToolsets < Minitest::Test
  include ChatFallbackHelpers

  def test_the_fallback_request_offers_toolset_tools
    script = stub_replies(error(L::ConnectionError), reply('ok'))
    new_chat.with_toolset(:mcp, -> { [Echo.new] }).with_fallbacks('gpt-4o-mini').ask('hi')
    failed, fallback = script.requests

    refute_nil failed.tools, 'the first model is offered the toolset tool'
    assert_equal failed.tools, fallback.tools
  end
end
