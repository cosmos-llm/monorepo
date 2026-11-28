# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'webmock/minitest'
require 'cosmos/llm/test_helper'

# Scripted chats, tools that cancel, and the cancelled events.
module ChatCancelHelpers
  include Cosmos::Llm::TestHelper

  L = Cosmos::Llm

  # A tool that runs a block, counting its runs.
  class Probe
    attr_reader :runs

    def initialize(name, &action)
      @name = name
      @action = action
      @runs = 0
    end

    def to_anthropic_schema = { name: @name, description: 'Probes', input_schema: { type: 'object' } }

    def call(input)
      @runs += 1
      @action ? @action.call(input) : "#{@name} done"
    end
  end

  def setup
    @events = []
    @handle = L.subscribe('cancelled') { |e| @events << e }
  end

  def teardown
    L.unsubscribe(@handle)
    clear_replies
    super
  end

  def new_chat = L.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test')

  def results(chat) = chat.messages.select(&:tool_result?).map(&:text)

  def assert_valid(chat) = assert_nil(L::History.validate!(chat.messages))
end

# Cancelling a stream from another thread.
class TestChatCancelStream < Minitest::Test
  include ChatCancelHelpers

  # Streams +chat+ in a thread that waits after the first chunk until
  # this thread has cancelled.
  def cancel_after_first_chunk(chat)
    seen = Queue.new
    go = Queue.new
    worker = Thread.new { streamed_ask(chat, seen, go) }
    seen.pop
    cancelled = chat.cancel('stop')
    go << true
    [worker.value, cancelled]
  end

  def streamed_ask(chat, seen, resume)
    chat.ask('Tell me a story') { |c| (seen << c.text) && resume.pop }
  rescue L::CancelledError => e
    e
  end

  def test_a_cancelled_stream_keeps_the_text_the_caller_saw
    stub_replies(reply('Once upon a time'), reply('Shorter.'))
    chat = new_chat
    error, cancelled = cancel_after_first_chunk(chat)

    assert cancelled
    assert_instance_of L::CancelledError, error
    assert_equal 'stop', error.message
    assert_predicate chat.messages.last, :cancelled?
    assert_equal 'Once', chat.messages.last.text
  end

  def test_the_next_ask_sends_a_valid_history
    script = stub_replies(reply('Once upon a time'), reply('Shorter.'))
    chat = new_chat
    cancel_after_first_chunk(chat)

    assert_valid chat
    assert_equal 'Shorter.', chat.ask('Shorter, please').text
    assert_equal %i[user assistant user], script.last_request.messages.map(&:role)
  end

  def test_the_cancelled_event
    stub_replies(reply('Once upon a time'))
    chat = new_chat
    cancel_after_first_chunk(chat)

    assert_equal({ 'stage' => 'stream', 'kept_partial' => true, 'closed_calls' => 0 }, @events.first.payload.to_h)
    assert_equal chat.id, @events.first.context['chat_id']
  end

  def test_half_streamed_tool_calls_are_dropped
    stub_replies(reply('Let me look', L::Block::ToolUse.new(id: 't', name: 'probe', input: { 'q' => 'x' })))
    chat = new_chat.with_tools(Probe.new('probe'))
    stream = 0
    assert_raises(L::CancelledError) { chat.ask('go') { (stream += 1) > 1 && chat.cancel } }

    assert_empty chat.messages.last.tool_calls
    assert_valid chat
  end

  def test_a_cancel_while_nothing_runs_does_nothing
    stub_replies(reply('fine'))
    chat = new_chat

    refute chat.cancel
    refute chat.running?
    assert_equal 'fine', chat.ask('hi').text
  end
end

# Cancelling between and inside tool calls.
class TestChatCancelTools < Minitest::Test
  include ChatCancelHelpers

  def two_calls = reply(L::Block::ToolUse.new(id: 'a', name: 'first', input: {}),
                        L::Block::ToolUse.new(id: 'b', name: 'second', input: {}))

  # A chat whose first tool cancels it, then returns +value+ (or checks the
  # token when +check+); +@second+ counts its runs.
  def cancelling_chat(value = 'first done', check: false)
    chat = new_chat
    @second = Probe.new('second')
    chat.with_tools(Probe.new('first') { chat.cancel && (check ? L::CancelToken.check! : value) }, @second)
  end

  def ask_cancelled(chat)
    assert_raises(L::CancelledError) { chat.ask('go') }
    chat
  end

  def test_cancel_between_two_tool_calls_closes_the_second
    script = stub_replies(two_calls, reply('after'))
    chat = ask_cancelled(cancelling_chat)

    assert_equal ['first done', L::ChatCancel::CANCELLED_NOT_RUN], results(chat)
    assert_equal 0, @second.runs
    assert_equal 1, script.requests.size, 'no request after the tools'
  end

  def test_the_cancelled_turn_is_valid_and_ended
    script = stub_replies(two_calls, reply('after'))
    chat = ask_cancelled(cancelling_chat)
    chat.complete

    assert_valid chat
    assert_equal [:cancelled, true], [chat.phase, chat.complete?]
    assert_equal 1, script.requests.size, 'nothing to do until the next message'
  end

  def test_the_next_ask_continues
    stub_replies(two_calls, reply('after'))

    assert_equal 'after', ask_cancelled(cancelling_chat).ask('never mind').text
  end

  def test_a_tool_that_checks_the_token_stops_and_says_so
    stub_replies(two_calls)
    chat = ask_cancelled(cancelling_chat(check: true))

    assert_equal [L::ChatCancel::CANCELLED_RUNNING, L::ChatCancel::CANCELLED_NOT_RUN], results(chat)
    assert(chat.messages.select(&:tool_result?).all? { |m| m.tool_results.first.is_error })
  end

  def test_the_event_counts_the_closed_calls
    stub_replies(two_calls)
    ask_cancelled(cancelling_chat)

    assert_equal({ 'stage' => 'tools', 'kept_partial' => false, 'closed_calls' => 1 }, @events.first.payload.to_h)
  end

  def test_calls_waiting_for_approval_are_closed_too
    stub_replies(two_calls)
    chat = new_chat
    chat.with_tools(Probe.new('first') { chat.cancel && 'ok' }, Probe.new('second'))
        .with_approval_policy { |request| request.tool == 'second' }
    assert_raises(L::CancelledError) { chat.ask('go') }

    refute_predicate chat, :waiting?
    assert_valid chat
  end
end

# Tokens: shared parents, the transport, the run loop's verbs.
class TestChatCancelTokens < Minitest::Test
  include ChatCancelHelpers

  def test_a_shared_token_cancels_later_runs
    stub_replies(reply('unused'))
    token = L::CancelToken.new
    chat = new_chat.with_cancel_token(token)
    token.cancel('shutting down')

    assert_equal 'shutting down', assert_raises(L::CancelledError) { chat.ask('hi') }.message
    assert_equal 0, scripted_replies.requests.size
    clear_replies
  end

  def test_generate_and_run_tools_are_cancellable
    stub_replies(reply(L::Block::ToolUse.new(id: 'a', name: 'first', input: {})))
    chat = new_chat
    chat.with_tools(Probe.new('first') { chat.cancel && L::CancelToken.check! })
    chat.ask_later('go').generate

    assert_raises(L::CancelledError) { chat.run_tools }
    assert_equal [L::ChatCancel::CANCELLED_RUNNING], results(chat)
  end

  def test_a_cancelled_error_is_never_retried_or_a_fallback
    script = stub_replies(reply('x', L::Block::ToolUse.new(id: 'a', name: 'first', input: {})), reply('unused'))
    chat = new_chat.with_fallbacks('gpt-4o-mini')
    chat.with_tools(Probe.new('first') { chat.cancel && 'ok' })
    assert_raises(L::CancelledError) { chat.ask('go') }

    assert_equal %w[gpt-4o], script.requests.map(&:model)
    clear_replies
  end

  def test_the_category_is_cancelled
    error = L::CancelledError.new

    assert_equal :cancelled, error.failure_category
    refute_predicate error, :retryable?
    assert_kind_of L::LocalError, error
  end
end

# Cancels that reach the HTTP transport: a request in flight, a backoff.
class TestChatCancelHttp < Minitest::Test
  L = Cosmos::Llm
  OPENAI = 'https://api.openai.com/v1/chat/completions'

  def setup = WebMock.disable_net_connect!

  def teardown
    WebMock.reset!
    L::Transport.sleeper = ->(_seconds) {}
  end

  def ok(text)
    { status: 200, headers: { 'Content-Type' => 'application/json' },
      body: JSON.generate('id' => 'c', 'object' => 'chat.completion', 'model' => 'gpt-4o',
                          'choices' => [{ 'index' => 0, 'message' => { 'role' => 'assistant', 'content' => text },
                                          'finish_reason' => 'stop' }],
                          'usage' => { 'prompt_tokens' => 3, 'completion_tokens' => 2, 'total_tokens' => 5 }) }
  end

  def chat = @chat ||= L.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk')

  def test_a_reply_that_arrives_after_a_cancel_is_dropped_but_paid_for
    stub_request(:post, OPENAI).to_return { chat.cancel && ok('late') }

    assert_raises(L::CancelledError) { chat.ask('hi') }
    assert_equal %i[user], chat.messages.map(&:role)
    assert_equal 5, chat.usage.total_tokens
  end

  def test_a_cancel_during_a_backoff_makes_no_further_attempt
    stub_request(:post, OPENAI).to_return({ status: 503, body: '{}' }, ok('unused'))
    L::Transport.sleeper = ->(_seconds) { chat.cancel }

    assert_raises(L::CancelledError) { chat.ask('hi') }
    assert_requested :post, OPENAI, times: 1
  end
end
