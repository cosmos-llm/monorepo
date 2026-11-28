# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'logger'
require 'stringio'
require 'webmock/minitest'

# A fresh bus per test, a recorder, and canned OpenAI replies.
module InstrumentationTestHelpers
  OPENAI = 'https://api.openai.com/v1/chat/completions'
  KEY = 'sk-test-0123456789abcdefSECRET'
  Instr = Cosmos::Llm::Instrumentation

  def setup
    Instr.reset!
    Cosmos::Llm.instrumenter = Instr::Bus.new
    @events = []
    Cosmos::Llm.subscribe { |event| @events << event }
  end

  def teardown
    Instr.reset!
    config = Cosmos::Llm.configuration
    config.logger = nil
    config.log_level = nil
    config.log_bodies = nil
    super # webmock/minitest resets its request log here
  end

  def names = @events.map(&:name)

  # The payload fields +keys+ of +event+.
  def fields(event, *keys) = keys.map { |k| event[k] }

  def named(name) = @events.select { |e| e.name == name }

  def dump = JSON.generate(@events.map(&:to_h))

  def reply(message, finish, prompt: 5, completion: 1)
    { 'id' => 'c1', 'model' => 'gpt-4o', 'object' => 'chat.completion',
      'usage' => { 'prompt_tokens' => prompt, 'completion_tokens' => completion,
                   'total_tokens' => prompt + completion },
      'choices' => [{ 'index' => 0, 'finish_reason' => finish, 'message' => message }] }
  end

  def text(content) = reply({ 'role' => 'assistant', 'content' => content }, 'stop', prompt: 9, completion: 2)

  def call(name, args)
    fn = { 'name' => name, 'arguments' => JSON.generate(args) }
    reply({ 'role' => 'assistant', 'content' => nil,
            'tool_calls' => [{ 'id' => 'call_1', 'type' => 'function', 'function' => fn }] }, 'tool_calls')
  end

  def json(body, status: 200)
    { status: status, body: JSON.generate(body), headers: { 'Content-Type' => 'application/json' } }
  end

  def serve(*responses)
    stub_request(:post, OPENAI).to_return(*responses)
  end

  def chat(**options)
    Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: KEY, **options)
  end

  def client = Cosmos::Llm::Client.new(:openai, api_key: KEY, model: 'gpt-4o')

  # A tool that echoes a secret-looking value.
  class Lookup
    def to_anthropic_schema
      { name: 'lookup', description: 'Looks up a customer',
        input_schema: { type: 'object', properties: { email: { type: 'string' } } } }
    end

    def call(input) = "customer #{input['email']} owes 42"
  end
end

# Events from the client and the chat: order, context and content.
class TestInstrumentationEvents < Minitest::Test
  include InstrumentationTestHelpers

  def run_one_tool_loop
    serve(json(call('lookup', { 'email' => 'alice@example.com' })), json(text('Alice owes 42.')))
    chat.with_tools(Lookup.new).ask('What does alice@example.com owe?')
  end

  def test_a_one_tool_loop_sends_request_usage_then_tool_call
    run_one_tool_loop

    assert_equal %w[request usage tool_call request usage chat], names
  end

  def test_events_carry_the_chat_and_the_turn
    chat_id = run_one_tool_loop && @events.last.payload.chat_id

    assert_equal([1, 1, 1, 2, 2, nil], @events.map { |e| e.context['turn'] })
    assert(@events.all? { |e| e.context['chat_id'] == chat_id })
  end

  def test_request_payloads
    run_one_tool_loop
    first, second = named('request')

    assert_equal [:completion, 'openai', 'gpt-4o', 1, 1, :ok, 'tool_calls'],
                 fields(first, :operation, :provider, :model, :messages, :tools, :status, :finish_reason)
    assert_equal 3, second[:messages]
    assert_equal [5, 1], fields(named('usage').first[:usage], :prompt_tokens, :completion_tokens)
  end

  def test_tool_call_and_chat_payloads
    run_one_tool_loop
    tool = named('tool_call').first

    assert_equal ['lookup', :ok, 'customer alice@example.com owes 42'.bytesize],
                 fields(tool, :name, :status, :output_bytes)
    assert_match(/\Acall_/, tool[:call_id])
    assert_equal [:done, 2, :ok], fields(@events.last, :stop, :steps, :status)
  end

  def test_no_event_holds_content_or_the_key
    run_one_tool_loop

    ['alice@example.com', 'owes', 'Looks up', KEY].each { |secret| refute_includes dump, secret }
  end

  # A {Lookup} that raises.
  class Failing < Lookup
    def call(_) = raise(ArgumentError, 'secret detail')
  end

  def test_a_failing_tool_reports_its_class_only
    serve(json(call('lookup', { 'email' => 'x' })), json(text('sorry')))
    chat.with_tools(Failing.new).ask('go')

    assert_equal [:error, 'ArgumentError'], fields(named('tool_call').first, :status, :error)
    refute_includes dump, 'secret detail'
  end

  def test_a_failed_request_reports_the_error_class
    serve(json({ 'error' => { 'message' => "bad key #{KEY}" } }, status: 401))

    assert_raises(Cosmos::Llm::Error) { client.completion(messages: [{ role: 'user', content: 'hi' }]) }
    event = @events.first
    assert_equal ['request', :error], [event.name, event[:status]]
    assert_match(/Error\z/, event[:error])
    refute_includes dump, KEY
  end

  def test_a_raising_chat_sends_a_chat_error_event
    serve(json({ 'error' => { 'message' => 'nope' } }, status: 400))

    assert_raises(Cosmos::Llm::Error) { chat.ask('hi') }
    assert_equal %w[request chat], names
    assert_equal [:error, nil, 0], fields(@events.last, :status, :stop, :steps)
  end

  SSE_EVENTS = [{ 'choices' => [{ 'index' => 0, 'delta' => { 'content' => 'hi' } }] },
                { 'choices' => [{ 'index' => 0, 'delta' => {}, 'finish_reason' => 'stop' }],
                  'usage' => { 'prompt_tokens' => 4, 'completion_tokens' => 1 } }].freeze

  def test_a_streamed_request
    sse = "#{SSE_EVENTS.map { |e| "data: #{JSON.generate(e)}\n\n" }.join}data: [DONE]\n\n"
    stub_request(:post, OPENAI).to_return(status: 200, body: sse, headers: { 'Content-Type' => 'text/event-stream' })

    client.stream(messages: [{ role: 'user', content: 'hi' }]) { |_| nil }
    assert_equal %w[request usage], names
    assert_equal [:stream, true, 'stop'], fields(@events.first, :operation, :stream, :finish_reason)
  end

  def test_each_failed_attempt_sends_retry_decided
    serve({ status: 429, headers: { 'Retry-After' => '1' } }, json(text('ok')))
    client.completion(messages: [{ role: 'user', content: 'hi' }])

    assert_equal %w[retry_decided request usage], names
    assert_equal ['api.openai.com', 1, '429', :retry, 1000, true],
                 fields(@events.first, :host, :attempt, :error, :decision, :delay_ms, :honored_retry_after)
  end

  def test_a_transport_failure_reports_the_class_and_the_stop
    stub_request(:post, OPENAI).to_raise(Faraday::ConnectionFailed.new("can't reach #{KEY}"))

    assert_raises(Cosmos::Llm::ConnectionError) { client.completion(messages: [{ role: 'user', content: 'hi' }]) }
    retries = named('retry_decided')
    assert_equal(%i[retry retry stop], retries.map { |e| e[:decision] })
    assert_equal ['Faraday::ConnectionFailed', :attempts_exhausted], fields(retries.last, :error, :stopped_because)
    refute_includes dump, KEY
  end

  def test_payloads_are_not_built_when_nobody_listens
    Cosmos::Llm.instrumenter = Instr::Bus.new
    built = false
    Instr.emit('request') { built = true }

    refute built
  end

  def test_a_raising_subscriber_does_not_break_the_request
    Cosmos::Llm.subscribe('request') { raise 'subscriber bug' }
    serve(json(text('ok')))

    _, err = capture_io { assert_equal 'ok', client.reply(messages: [Cosmos::Llm::Message.user('hi')]).text }
    assert_includes err, 'a request event subscriber raised RuntimeError'
    assert_includes names, 'usage'
  end
end

# The bus, the ActiveSupport adapter and the event IRs.
class TestInstrumentationBus < Minitest::Test
  include InstrumentationTestHelpers

  def event(name = 'chat') = Instr::Event.new(name: name, payload: Instr::ChatEvent.new(steps: 1))

  def test_patterns
    bus = Instr::Bus.new
    seen = Hash.new { |h, k| h[k] = [] }
    { name: 'usage', suffixed: 'usage.cosmos_llm', regexp: /\A(chat|tool_call)\z/ }.each do |key, pattern|
      bus.subscribe(pattern) { |e| seen[key] << e.name }
    end
    %w[usage chat request].each { |n| bus.publish(event(n)) }

    assert_equal({ name: %w[usage], suffixed: %w[usage], regexp: %w[chat] }, seen)
  end

  def test_listening
    bus = Instr::Bus.new
    bus.subscribe(/chat/) { |_| nil }

    assert_equal([true, false], %w[chat request].map { |n| bus.listening?(n) })
  end

  def test_unsubscribe
    bus = Instr::Bus.new
    got = []
    handle = bus.subscribe { |e| got << e }
    bus.unsubscribe(handle)
    bus.publish(event)

    assert_empty got
  end

  # Enough of ActiveSupport::Notifications for the adapter.
  class FakeNotifications
    attr_reader :sent

    def initialize
      @subs = []
      @sent = []
    end

    def subscribe(pattern, &block)
      @subs << [pattern, block]
      @subs.last
    end

    def unsubscribe(handle) = @subs.delete(handle)

    def instrument(name, payload)
      @sent << [name, payload]
      @subs.each { |pattern, block| block.call(name, Time.now, Time.now, 'id', payload) if pattern.match?(name) }
    end
  end

  def usage_event
    usage = Cosmos::Llm::Usage.new(prompt_tokens: 3, completion_tokens: 2)
    Instr::Event.new(name: 'usage', timestamp_ms: 5, context: { chat_id: 'c' },
                     payload: Instr::UsageEvent.new(provider: 'openai', model: 'm', usage: usage))
  end

  def test_notifications_adapter_round_trips_the_ir
    notifications = FakeNotifications.new
    adapter = Instr::NotificationsAdapter.new(notifications)
    got = []
    adapter.subscribe('usage') { |e| got << e }
    [sent = usage_event, event('chat')].each { |e| adapter.publish(e) }

    name, payload = notifications.sent.first
    assert_equal 'usage.cosmos_llm', name
    assert_equal ['m', { 'chat_id' => 'c' }], payload.values_at(:model, :context)
    assert_equal [sent], got
  end

  def test_active_support_is_the_default_when_loaded
    made_namespace = !defined?(::ActiveSupport)
    Object.const_set(:ActiveSupport, Module.new) if made_namespace
    made = !defined?(::ActiveSupport::Notifications)
    ::ActiveSupport.const_set(:Notifications, FakeNotifications.new) if made
    Instr.reset!

    assert_instance_of Instr::NotificationsAdapter, Cosmos::Llm.instrumenter
  ensure
    ::ActiveSupport.send(:remove_const, :Notifications) if made
    Object.send(:remove_const, :ActiveSupport) if made_namespace
    Instr.reset!
  end

  GOLDEN = File.expand_path('../golden/instrumentation/events.json', __dir__)

  def test_golden_events_round_trip
    golden = JSON.parse(File.read(GOLDEN))

    assert_equal Instr::PAYLOADS.keys.sort, golden.map { |h| h['name'] }.sort
    golden.each { |h| assert_equal h, Instr::Event.from_h(h).to_h }
  end

  def test_from_h_rejects_a_newer_envelope_and_unknown_names
    assert_raises(ArgumentError) { Instr::Event.from_h('v' => 2, 'name' => 'chat', 'payload' => {}) }
    assert_raises(ArgumentError) { Instr::Event.from_h('v' => 1, 'name' => 'nope', 'payload' => {}) }
  end
end

# The logger: one line per event, and bodies only when asked, scrubbed.
class TestInstrumentationLog < Minitest::Test
  include InstrumentationTestHelpers

  def log_to(level: :info, bodies: false)
    @log = StringIO.new
    config = Cosmos::Llm.configuration
    config.logger = Logger.new(@log)
    config.log_level = level
    config.log_bodies = bodies
  end

  def test_events_are_logged_as_metadata
    log_to
    serve(json(text('the answer')))
    client.completion(messages: [{ role: 'user', content: 'a question' }])

    assert_match(/cosmos-llm request operation=completion provider=openai model=gpt-4o .*status=ok/, @log.string)
    refute_match(/usage/, @log.string) # debug only
    refute_includes @log.string, 'a question'
  end

  def test_debug_logs_usage_and_retries_warn
    log_to(level: :debug)
    serve({ status: 503 }, json(text('ok')))
    client.completion(messages: [{ role: 'user', content: 'hi' }])

    assert_match(/WARN.*cosmos-llm retry_decided host=api.openai.com attempt=1 error=503 decision=retry/, @log.string)
    assert_match(/cosmos-llm usage .*prompt_tokens=9 completion_tokens=2/, @log.string)
    refute_includes @log.string, '"messages"' # no bodies without log_bodies
  end

  def test_bodies_with_log_bodies_never_contain_the_api_key
    log_to(level: :debug, bodies: true)
    serve(json({ 'error' => { 'message' => "Incorrect API key provided: #{KEY}" } }, status: 401))

    assert_raises(Cosmos::Llm::Error) { client.completion(messages: [{ role: 'user', content: 'hello there' }]) }
    assert_includes @log.string, 'hello there'
    assert_includes @log.string, 'Incorrect API key provided: [REDACTED:credential]'
    refute_includes @log.string, KEY
  end

  def test_streamed_bodies_with_log_bodies
    log_to(level: :debug, bodies: true)
    stub_request(:post, OPENAI).to_return(status: 200, body: "data: [DONE]\n\n",
                                          headers: { 'Content-Type' => 'text/event-stream' })
    client.stream(messages: [{ role: 'user', content: 'stream me' }]) { |_| nil }

    assert_includes @log.string, 'stream me'
    assert_includes @log.string, 'cosmos-llm response chat/completions 200 (streamed)'
    refute_includes @log.string, KEY
  end

  def test_body_filter
    filter = Instr::BodyFilter.new(headers: { 'x-goog-api-key' => 'AIzaSECRETKEY', 'Content-Type' => 'json' },
                                   url: 'models/g:generate?key=QUERYSECRET&alt=sse', redactor: nil)

    assert_equal 'models/g:generate?key=[REDACTED:credential]&alt=sse',
                 filter.url('models/g:generate?key=QUERYSECRET&alt=sse')
    assert_equal({ 'api_key' => '[REDACTED:credential]', 'max_tokens' => 5, 'text' => 'k [REDACTED:credential]',
                   'nested' => ['[REDACTED:credential] x'] },
                 filter.filter({ 'api_key' => 'anything', 'max_tokens' => 5, 'text' => 'k AIzaSECRETKEY',
                                 'nested' => ['QUERYSECRET x'] }))
  end

  OBSERVE_LIB = File.expand_path('../../../cosmos-llm-ruby-observe/lib', __dir__)

  def test_body_filter_runs_the_observe_redactor_when_loaded
    skip 'cosmos-llm-observe is not next to this gem' unless File.directory?(OBSERVE_LIB)
    $LOAD_PATH.unshift(OBSERVE_LIB) unless $LOAD_PATH.include?(OBSERVE_LIB)
    require 'cosmos/llm/observe'

    out = Instr::BodyFilter.new.filter({ 'text' => 'mail bob@example.com, key sk-lf-0123456789abcdef0123' })
    assert_equal({ 'text' => 'mail [REDACTED:email], key [REDACTED:langfuse]' }, out)
  end

  def test_below_threshold_nothing_is_written
    log_to(level: :error)
    serve(json(text('ok')))
    client.completion(messages: [{ role: 'user', content: 'hi' }])

    assert_empty @log.string
  end
end

# Tool results through the event hook: success and a self-reported error.
class TestInstrumentationToolResults < Minitest::Test
  include InstrumentationTestHelpers

  def tool_result(chat) = chat.messages.find { |m| m.role == :tool }.content.first

  def test_a_successful_tool_result_is_not_marked_as_an_error
    serve(json(call('lookup', { 'email' => 'alice@example.com' })), json(text('Alice owes 42.')))
    c = chat.with_tools(Lookup.new)
    c.ask('What does alice@example.com owe?')

    refute tool_result(c).is_error, 'a tool that returned normally must not be sent as an error'
  end

  # A tool in the +call_outcome+ shape (a +Tool::Definition+) that reports
  # its own failure without raising.
  class SelfReportedFailure < Lookup
    Outcome = Struct.new(:content, :is_error)

    def call_outcome(_input, _call) = Outcome.new('not found', true)
  end

  def test_a_tool_reported_error_is_an_error_without_an_exception_class
    serve(json(call('lookup', { 'email' => 'x' })), json(text('sorry')))
    c = chat.with_tools(SelfReportedFailure.new)
    c.ask('go')

    assert_equal [:error, nil], fields(named('tool_call').first, :status, :error)
    assert tool_result(c).is_error
  end
end
