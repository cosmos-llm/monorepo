# frozen_string_literal: true

require 'test_helper'
require 'mocha/minitest'
require 'cosmos/llm/test_helper'

# Shared setup for the scripted provider's tests.
module ScriptedTestSupport
  include Cosmos::Llm::TestHelper

  S = Cosmos::Llm::Scripted
  B = Cosmos::Llm::Block

  def user(text = 'hi') = { messages: [{ role: 'user', content: text }] }

  def client(*steps, **options)
    @script = S::Script.new(*steps, **options)
    Cosmos::Llm.new(:scripted, script: @script, model: 'm')
  end

  def rich_reply
    reply(thinking('Plan: look it up.', signature: 'sig'), 'Let me check the weather.',
          tool_call(:weather, city: 'Zürich'), tool_call(:time, zone: 'CET'),
          usage: usage(prompt_tokens: 20, completion_tokens: 9))
  end

  # A client that never retries.
  def once(*steps) = Cosmos::Llm.new(:scripted, script: S::Script.new(*steps), max_retries: 0)
end

# Replies: text, tool calls, usage, requests.
class TestScriptedReplies < Minitest::Test
  include ScriptedTestSupport

  def test_a_text_reply_reads_like_a_provider_response
    response = client('Hello there').completion(**user)

    assert_equal ['Hello there', 'stop', false], [response.text, response.finish_reason, response.tool_use?]
    assert_equal 'Hello there', response.choices.first.message.content
    assert_equal %w[scripted m], response.to_message.meta.values_at(:provider, :model)
  end

  def test_default_usage_is_an_estimate_that_grows_with_the_reply
    short = client('Hi').completion(**user).usage
    long = client('A much longer reply than that one').completion(**user).usage

    assert_equal :estimated, short.source
    assert_operator long.completion_tokens, :>, short.completion_tokens
    assert_equal 1, short.prompt_tokens
  end

  def test_scripted_usage_and_cost
    response = client(reply('ok', usage: usage(prompt_tokens: 10, completion_tokens: 2)), cost: 0.01)
               .completion(**user)

    assert_equal 12, response.usage.total_tokens
    assert_in_delta 0.01, response.usage.cost
    assert_equal :available, response.usage.cost_status.type
  end

  def test_tool_calls_get_ids_in_script_order
    c = client(reply('Checking.', tool_call(:a, x: 1), tool_call(:b)), tool_call(:c))
    ids = Array.new(2) { c.completion(**user).tool_calls.map { |t| t['id'] } }

    assert_equal [%w[call_1 call_2], %w[call_3]], ids
  end

  def test_tool_call_arguments_may_be_one_hash
    assert_equal({ 'id' => 7 }, client(tool_call(:b, { 'id' => 7 })).completion(**user).tool_calls.first['input'])
  end

  def test_a_reply_with_tool_calls_finishes_with_tool_calls
    response = client(reply('Checking.', tool_call(:a))).completion(**user)

    assert_equal ['tool_calls', 'Checking.', true], [response.finish_reason, response.text, response.tool_use?]
  end

  def test_choices_carry_tool_calls_in_the_function_call_shape
    call = client(tool_call(:a, x: 1)).completion(**user).choices.first.message.tool_calls.first

    assert_equal({ 'name' => 'a', 'arguments' => '{"x":1}' }, call['function'])
  end

  def test_requests_are_recorded
    c = client('one', 'two')
    c.completion(**user('first'))
    c.completion(**user('second'))

    assert_equal 2, @script.requests.size
    assert_equal 'second', @script.last_request.messages.last[:content]
    assert_predicate @script, :done?
  end

  def test_running_past_the_script_raises
    c = client('only')
    c.completion(**user)

    error = assert_raises(S::ExhaustedError) { c.completion(**user) }
    assert_match(/1 step\(s\) scripted, request 2 received/, error.message)
    assert_kind_of Cosmos::Llm::ConfigurationError, error
  end

  # Without a transport sleeper (the suite sets a no-op one), the interval
  # really sleeps.
  def test_interval_waits_before_each_streamed_chunk
    saved = Cosmos::Llm::Transport.custom_sleeper
    Cosmos::Llm::Transport.sleeper = nil
    c = client('a b c', interval: 0.05)
    c.provider.expects(:sleep).with(0.05).times(4)

    c.stream(**user) { |_chunk| nil }
  ensure
    Cosmos::Llm::Transport.sleeper = saved
  end

  def test_scripts_round_trip_through_tagged_hashes
    script = S::Script.new(rich_reply, chunks(Cosmos::Llm::StreamChunk.text('x')),
                           error(:rate_limit, 'slow down', after: 'Par', retry_after: 1), chunking: 4)
    back = S::Script.from_h(JSON.parse(JSON.generate(script.to_h)))

    assert_equal script.to_h, back.to_h
    assert_equal 4, back.chunking.mode
  end

  def test_an_error_step_reads_back_its_class
    hash = S::Script.new(error(:rate_limit, 'slow down')).to_h

    assert_equal Cosmos::Llm::RateLimitError, S::Script.from_h(hash).steps.first.error
  end

  def test_a_scripted_provider_without_a_script_says_so
    error = assert_raises(Cosmos::Llm::ConfigurationError) { Cosmos::Llm.new(:scripted).completion(**user) }

    assert_match(/stub_replies/, error.message)
  end
end

# Streaming: chunks add up to the non-streamed reply.
class TestScriptedStreaming < Minitest::Test
  include ScriptedTestSupport

  def comparable(message)
    message.with(content: message.content.map { |b| b.is_a?(B::ToolUse) ? b.with(id: 'x') : b })
  end

  [:whole, :per_word, :per_character, 3].each do |chunking|
    define_method("test_streaming_adds_up_to_the_completion_#{chunking}") do
      completed = client(rich_reply, chunking: chunking).completion(**user).to_message
      chunks = []
      streamed = client(rich_reply, chunking: chunking).stream(**user) { |chunk| chunks << chunk }

      assert_equal comparable(completed), comparable(streamed)
      assert_equal %w[call_1 call_2], streamed.tool_calls.map(&:provider_id)
      assert_equal 'Let me check the weather.', chunks.map(&:delta).join
    end
  end

  def test_per_word_streams_several_text_fragments
    chunks = []
    client('one two three').stream(**user) { |chunk| chunks << chunk.text }

    assert_equal ['one', ' two', ' three'], chunks.reject(&:empty?)
  end

  def test_chunks_are_streamed_as_given
    script_chunks = [Cosmos::Llm::StreamChunk.text('He'), Cosmos::Llm::StreamChunk.text('llo'),
                     Cosmos::Llm::StreamChunk.new(finish_reason: 'stop')]
    seen = []
    message = client(script_chunks).stream(**user) { |chunk| seen << chunk }

    assert_equal script_chunks, seen
    assert_equal 'Hello', message.text
    assert_equal 'Hello', client(chunks(script_chunks)).completion(**user).text
  end
end

# Scripted errors, retries and failure categories.
class TestScriptedErrors < Minitest::Test
  include ScriptedTestSupport

  def test_a_retryable_error_is_retried_under_the_transport_policy
    c = client(error(Cosmos::Llm::RateLimitError, retry_after: 2), 'Second try.')

    assert_equal 'Second try.', c.completion(**user).text
    assert_equal 2, @script.requests.size
    assert_equal [2000], @script.backoffs
  end

  def test_retries_stop_at_max_attempts_and_raise_the_error
    c = Cosmos::Llm.new(:scripted, script: S::Script.new(*Array.new(3) { error(:server) }, 'never'), max_retries: 2)

    assert_raises(Cosmos::Llm::ServerError) { c.completion(**user) }
    assert_equal 1, c.provider.script.remaining
  end

  def test_max_retries_zero_raises_the_first_error
    assert_raises(Cosmos::Llm::RateLimitError) { once(error(:rate_limit), 'unused').completion(**user) }
  end

  def test_a_retry_past_the_script_raises_the_error_not_exhaustion
    assert_raises(Cosmos::Llm::RateLimitError) { client(error(:rate_limit)).completion(**user) }
  end

  def test_non_retryable_errors_and_timeouts_raise_at_once
    assert_raises(Cosmos::Llm::AuthenticationError) { client(error(:authentication), 'x').completion(**user) }
    assert_raises(Cosmos::Llm::TimeoutError) { client(error(Cosmos::Llm::TimeoutError), 'x').completion(**user) }
    assert_equal 1, @script.remaining
  end

  def test_an_exception_instance_is_raised_as_it_is
    boom = Cosmos::Llm::InvalidRequestError.new('bad field')

    assert_same boom, assert_raises(Cosmos::Llm::InvalidRequestError) { client(boom).completion(**user) }
  end

  def test_an_error_mid_stream_follows_the_chunks_before_it
    seen = []
    c = client(error(:server, after: 'Partial answer'), 'unused')

    assert_raises(Cosmos::Llm::ServerError) { c.stream(**user) { |chunk| seen << chunk.text } }
    assert_equal 'Partial answer', seen.join
    assert_equal 1, @script.remaining
  end

  def test_a_mid_stream_error_on_the_completion_path_fails_the_request
    assert_raises(Cosmos::Llm::ServerError) { client(error(:server, after: 'Partial')).completion(**user) }
  end

  def supported_categories
    Cosmos::Llm::Failure::CATEGORIES.select do |category|
      S.error(category)
    rescue ArgumentError
      false
    end
  end

  def test_every_category_an_error_stands_for_classifies_back
    supported_categories.each do |category|
      raised = assert_raises(Cosmos::Llm::AnyError) { once(error(category)).completion(**user) }
      assert_equal category, Cosmos::Llm::Failure.classify_error(raised).category, category.inspect
    end
    assert_empty %i[context_length tool_error rate_limit] - supported_categories
  end

  def test_a_category_no_error_stands_for_is_refused
    assert_raises(ArgumentError) { S.error(:aborted) }
  end

  def test_context_length_is_an_invalid_request_with_an_overflow_message
    raised = assert_raises(Cosmos::Llm::InvalidRequestError) { client(error(:context_length)).completion(**user) }

    assert_match(/context length/, raised.message)
  end
end

# stub_replies: scoping, interception and leftovers.
class TestScriptedHelper < Minitest::Test
  include ScriptedTestSupport

  def test_stub_replies_answers_for_every_provider_inside_the_block
    real = Cosmos::Llm::Providers.provider_class_for(:openai)
    text = stub_replies('Hello from the stub') do
      Cosmos::Llm.new(:openai, model: 'gpt-4o').completion(**user).text
    end

    assert_equal 'Hello from the stub', text
    assert_equal real, Cosmos::Llm::Providers.provider_class_for(:openai)
  end

  def test_stub_replies_without_intercept_leaves_providers_alone
    stub_replies('x', intercept: false) do
      assert_equal Cosmos::Llm::Providers::OpenAI, Cosmos::Llm::Providers.provider_class_for(:openai)
      Cosmos::Llm.new(:scripted).completion(**user)
    end
  end

  def test_a_block_that_leaves_replies_unused_raises
    assert_raises(S::UnusedRepliesError) { stub_replies('one', 'two') { Cosmos::Llm.new(:scripted).completion(**user) } }
    assert_nil scripted_replies
  end

  def test_stub_replies_without_a_block_lasts_until_cleared
    script = stub_replies('one')

    assert_same script, scripted_replies
    assert_equal Cosmos::Llm::Providers::Scripted, Cosmos::Llm::Providers.provider_class_for(:anthropic)
    clear_replies

    assert_nil scripted_replies
    assert_equal Cosmos::Llm::Providers::Anthropic, Cosmos::Llm::Providers.provider_class_for(:anthropic)
  end

  def test_stream_through_the_client_returns_the_message
    stub_replies(reply('Hi there', usage: usage(prompt_tokens: 3, completion_tokens: 2))) do
      message = Cosmos::Llm.new(:openai, model: 'gpt-4o').stream(**user) { |_chunk| nil }

      assert_equal ['Hi there', 5, 'gpt-4o'], [message.text, message.meta[:usage].total_tokens, message.meta[:model]]
    end
  end
end
