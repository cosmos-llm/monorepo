# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'cosmos/llm/test_helper'

# Tools for the tool-options tests.
module ChatToolOptionsHelpers
  include Cosmos::Llm::TestHelper

  L = Cosmos::Llm

  # A tool that sleeps, then answers with its input, and records when it
  # ran.
  class Nap
    attr_reader :spans

    def initialize(name = 'nap', seconds: 0.1, exclusive: false, approval: false)
      @name = name
      @seconds = seconds
      @exclusive = exclusive
      @approval = approval
      @spans = []
      @lock = Mutex.new
    end

    def to_anthropic_schema = { name: @name, description: 'Naps', input_schema: { type: 'object' } }

    def exclusive? = @exclusive

    def approval_required?(_input, _call) = @approval

    def call(input)
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sleep(@seconds)
      @lock.synchronize { @spans << [start, Process.clock_gettime(Process::CLOCK_MONOTONIC)] }
      "#{@name} #{input['n']}"
    end
  end

  def teardown
    clear_replies
    L::Instrumentation.reset!
    super
  end

  # A chat on the +:scripted+ provider, which reads whichever script
  # +stub_replies+ made active at each request, so the chat can be built
  # before the replies are stubbed.
  def new_chat(*tools)
    L.chat(provider: :scripted, model: 'gpt-4o').with_tools(*tools)
  end

  def naps(name, count) = Array.new(count) { |i| tool_call(name, n: i + 1) }

  def results(chat) = chat.messages.select(&:tool_result?).map(&:text)

  def tool_results(chat) = chat.messages.select(&:tool_result?).flat_map(&:tool_results)

  # Asks +chat+ after a reply that makes +calls+; returns the milliseconds
  # it took.
  def ask_timed(chat, *calls)
    stub_replies(reply(*calls), reply('done'))
    L::Instrumentation.timed { chat.ask('go') }.last
  end

  def overlapping?(spans_a, spans_b)
    spans_a.any? { |a0, a1| spans_b.any? { |b0, b1| a0 < b1 && b0 < a1 } }
  end

  def events(name)
    list = []
    L.subscribe(name) { |e| list << e }
    list
  end
end

# Running the calls of one reply on threads.
class TestChatToolConcurrency < Minitest::Test
  include ChatToolOptionsHelpers

  def test_three_sleeping_tools_run_together_and_keep_call_order
    chat = new_chat(Nap.new).with_tool_options(concurrency: :threads)

    assert_operator ask_timed(chat, *naps('nap', 3)), :<, 200
    assert_equal ['nap 1', 'nap 2', 'nap 3'], results(chat)
    assert_equal chat.messages[1].tool_calls.map(&:id), chat.messages[2..4].map(&:tool_result_id)
  end

  def test_without_concurrency_calls_run_one_after_another
    chat = new_chat(Nap.new(seconds: 0.05))

    assert_operator ask_timed(chat, *naps('nap', 3)), :>=, 150
    assert_equal ['nap 1', 'nap 2', 'nap 3'], results(chat)
  end

  # Runs nap, nap, lock (exclusive), nap on four threads.
  def run_with_lock
    @nap = Nap.new('nap', seconds: 0.05)
    @lock = Nap.new('lock', seconds: 0.05, exclusive: true)
    chat = new_chat(@nap, @lock).with_tool_options(concurrency: true, workers: 4)
    ask_timed(chat, *naps('nap', 2), tool_call('lock', n: 3), tool_call('nap', n: 4))
    chat
  end

  def test_an_exclusive_tool_never_overlaps_another
    chat = run_with_lock

    refute overlapping?(@lock.spans, @nap.spans)
    assert_equal ['nap 1', 'nap 2', 'lock 3', 'nap 4'], results(chat)
  end

  def test_the_calls_before_an_exclusive_one_still_run_together
    run_with_lock

    assert overlapping?(*@nap.spans.first(2).map { |span| [span] })
  end

  def test_workers_bound_the_threads
    chat = new_chat(Nap.new(seconds: 0.05)).with_tool_options(concurrency: :threads, workers: 2)

    assert_includes 100...190, ask_timed(chat, *naps('nap', 4))
  end

  def test_tool_call_events_keep_the_chat_context_on_worker_threads
    seen = events('tool_call')
    chat = new_chat(Nap.new(seconds: 0.01)).with_tool_options(concurrency: :threads)

    ask_timed(chat, *naps('nap', 2))

    assert_equal [{ 'chat_id' => chat.id, 'turn' => 1 }] * 2, seen.map(&:context)
  end

  # An +around:+ hook that sets a thread-local tenant and records, after
  # the call, the thread it ran on and the tenant it saw.
  def tenant_hook(seen)
    lambda do |call, &run|
      Thread.current[:tenant] = "t-#{call.input['n']}"
      run.call.tap { seen << [Thread.current, Thread.current[:tenant]] }
    end
  end

  def test_around_runs_on_the_thread_of_each_call
    seen = Queue.new
    chat = new_chat(Nap.new(seconds: 0.01)).with_tool_options(concurrency: :threads, around: tenant_hook(seen))

    ask_timed(chat, *naps('nap', 2))

    threads, tenants = Array.new(2) { seen.pop }.transpose
    refute_includes threads, Thread.current
    assert_equal %w[t-1 t-2], tenants.sort
  end

  def test_an_unknown_mode_raises
    assert_raises(ArgumentError) { new_chat.with_tool_options(concurrency: :fibers) }
    assert_raises(ArgumentError) { new_chat.with_tool_options(workers: 0) }
    assert_raises(ArgumentError) { new_chat.with_tool_options(colour: :red) }
  end
end

# Approvals stay per call when the rest run on threads.
class TestChatToolConcurrencyApprovals < Minitest::Test
  include ChatToolOptionsHelpers

  def setup
    @free = Nap.new('free', seconds: 0.05)
    @chat = new_chat(@free, Nap.new('gated', seconds: 0.01, approval: true))
            .with_tool_options(concurrency: :threads)
    ask_timed(@chat, tool_call('free', n: 1), tool_call('gated', n: 2), tool_call('free', n: 3))
  end

  def test_the_calls_that_need_nothing_run_together_while_one_waits
    assert_predicate @chat, :waiting?
    assert_equal ['gated'], @chat.pending_approvals.map(&:tool)
    assert_equal ['free 1', 'free 3'], results(@chat)
    assert overlapping?(@free.spans.first(1), @free.spans.drop(1))
  end

  def test_an_approval_runs_the_waiting_call_once
    @chat.approve(@chat.pending_approvals.first)
    @chat.complete

    assert_equal ['free 1', 'free 3', 'gated 2'], results(@chat)
    assert_equal :complete, @chat.phase
  end
end

# The cap on calls per reply.
class TestChatToolCallCap < Minitest::Test
  include ChatToolOptionsHelpers

  def test_calls_over_the_cap_get_an_error_result
    nap = Nap.new(seconds: 0)
    chat = new_chat(nap).with_tool_options(calls: 2)

    ask_timed(chat, *naps('nap', 3))

    assert_equal [false, false, true], tool_results(chat).map(&:is_error)
    assert_match(/at most 2 tool calls/, tool_results(chat).last.text)
    assert_equal [2, :complete], [nap.spans.size, chat.phase]
  end

  def test_a_capped_reply_sends_one_event
    seen = events('tool_calls_capped')

    ask_timed(new_chat(Nap.new(seconds: 0)).with_tool_options(calls: 2), *naps('nap', 3))

    assert_equal([[3, 2, 1]], seen.map { |e| [e[:requested], e[:allowed], e[:capped]] })
  end

  def test_a_capped_call_is_never_asked_about
    gated = Nap.new('gated', seconds: 0, approval: true)
    chat = new_chat(Nap.new(seconds: 0), gated).with_tool_options(calls: :one)

    ask_timed(chat, tool_call('nap', n: 1), tool_call('gated', n: 2))

    refute_predicate chat, :waiting?
    assert_empty gated.spans
    assert_equal :complete, chat.phase
  end

  def test_one_call_asks_the_provider_for_one_call_per_reply
    stub_replies(reply('ok'))
    new_chat(Nap.new).with_tool_options(calls: :one).ask('hi')
    request = scripted_replies.last_request

    assert_equal L::ToolChoice.new(mode: :auto, parallel: false), request.tool_choice
    body = L::Protocols::ChatCompletions.new.render_chat(request, provider: 'openai')
    assert_equal ['auto', false], body.values_at('tool_choice', 'parallel_tool_calls')
  end

  def test_the_cap_and_choice_are_saved_with_the_chat
    chat = new_chat(Nap.new).with_tool_options(calls: 3, choice: :required)
    again = L::Chat.from_h(JSON.parse(JSON.generate(chat.to_h)))

    assert_equal [3, L::ToolChoice.new(mode: :required)], [again.settings.tool_calls, again.settings.tool_choice]
  end

  def test_calls_must_be_many_one_or_a_positive_integer
    assert_raises(ArgumentError) { new_chat.with_tool_options(calls: 0) }
    assert_raises(ArgumentError) { new_chat.with_tool_options(calls: :few) }
    assert_nil new_chat.with_tool_options(calls: 2).with_tool_options(calls: :many).settings.tool_calls
  end
end

# The portable tool choice and the round limit.
class TestChatToolChoice < Minitest::Test
  include ChatToolOptionsHelpers

  def test_a_forced_choice_holds_for_the_first_request_of_a_turn_only
    stub_replies(reply(tool_call('nap', n: 1)), reply('done'))
    new_chat(Nap.new(seconds: 0)).with_tool_options(choice: :nap).ask('go')

    assert_equal [L::ToolChoice.new(mode: :tool, name: 'nap'), L::ToolChoice.new(mode: :auto)],
                 scripted_replies.requests.map(&:tool_choice)
  end

  def test_a_tool_given_as_an_object_names_the_choice
    nap = Nap.new

    assert_equal 'nap', new_chat(nap).with_tool_options(choice: nap).settings.tool_choice.name
  end

  def test_a_choice_naming_no_offered_tool_raises_before_any_request
    stub_replies(reply('never'))
    chat = new_chat(Nap.new).with_tool_options(choice: :search)

    assert_raises(L::InvalidToolChoiceError) { chat.ask('go') }
    assert_empty scripted_replies.requests
  end

  def test_required_without_tools_raises
    chat = new_chat.with_tool_options(choice: :required)

    error = assert_raises(L::InvalidToolChoiceError) { chat.completion_request }
    assert_kind_of L::InvalidRequestError, error
  end

  def test_auto_without_tools_is_left_out
    assert_nil new_chat.with_tool_options(choice: :auto).completion_request.tool_choice
  end
end

# with_tool_options(rounds:).
class TestChatToolRounds < Minitest::Test
  include ChatToolOptionsHelpers

  def setup
    stub_replies(reply(tool_call('nap', n: 1)), reply(tool_call('nap', n: 2)), reply('done'))
    @chat = new_chat(Nap.new(seconds: 0)).with_tool_options(rounds: 1)
  end

  def test_the_round_limit_raises_with_a_valid_history
    error = assert_raises(L::ToolRoundLimitError) { @chat.ask('go') }

    assert_equal [1, :needs_generate], [error.rounds, @chat.phase]
    assert_kind_of L::LocalError, error
    assert_equal :limit_reached, error.failure_category
  end

  def test_each_complete_gets_a_fresh_count
    assert_raises(L::ToolRoundLimitError) { @chat.ask('go') }
    assert_raises(L::ToolRoundLimitError) { @chat.complete }

    assert_equal 'done', @chat.complete.text
  end
end

# Each protocol lowers the portable choice.
class TestToolChoiceLowering < Minitest::Test
  L = Cosmos::Llm
  P = L::Protocols
  TOOLS = [{ 'name' => 'search', 'input_schema' => { 'type' => 'object' } }].freeze

  def request(choice, tools: TOOLS)
    L::CompletionRequest.from_options(model: 'm', messages: [L::Message.user('hi')], tools: tools, tool_choice: choice)
  end

  def openai_tools = L::ToolSchema.lower(TOOLS, P::ChatCompletions)

  def chat_completions(choice) = P::ChatCompletions.new.render_chat(request(choice, tools: openai_tools),
                                                                    provider: 'openai')

  def anthropic(choice) = P::AnthropicMessages.new.render_chat(request(choice))['tool_choice']

  def gemini(choice) = P::Gemini.new.render_chat(request(choice))[:toolConfig]

  def cohere(choice) = P::CohereChat.new.render_chat(request(choice, tools: openai_tools))['tool_choice']

  def test_chat_completions
    assert_equal(%w[auto required], [chat_completions(:auto), chat_completions('any')].map { |b| b['tool_choice'] })
    assert_equal({ 'type' => 'function', 'function' => { 'name' => 'search' } },
                 chat_completions(L::ToolChoice.coerce(:search))['tool_choice'])
    refute chat_completions(L::ToolChoice.new(mode: :none, parallel: false)).key?('parallel_tool_calls')
  end

  def test_anthropic_reads_and_writes_its_own_shape
    assert_equal [{ 'type' => 'auto' }, { 'type' => 'any' }], [anthropic('auto'), anthropic(:required)]
    assert_equal({ 'type' => 'tool', 'name' => 'search', 'disable_parallel_tool_use' => true },
                 anthropic(L::ToolChoice.coerce('search', parallel: false)))
    assert_equal({ 'type' => 'tool', 'name' => 'search' },
                 anthropic({ type: 'function', function: { name: 'search' } }))
  end

  def test_gemini_uses_function_calling_config
    assert_equal({ functionCallingConfig: { mode: 'AUTO' } }, gemini('auto'))
    assert_equal({ functionCallingConfig: { mode: 'ANY', allowedFunctionNames: ['search'] } },
                 gemini(L::ToolChoice.coerce(:search)))
    assert_nil P::Gemini.new.check_options!(:chat, request('required'))
  end

  def test_cohere_drops_auto
    assert_equal [nil, 'REQUIRED', 'NONE'], [cohere('auto'), cohere(:required), cohere('none')]
  end

  def test_cohere_cannot_force_one_tool
    error = assert_raises(L::UnsupportedParameterError) do
      P::CohereChat.new.check_options!(:chat, request(L::ToolChoice.coerce(:search)))
    end

    assert_equal 'tool_choice', error.parameter
  end

  def test_an_unread_provider_shape_is_sent_as_it_is
    shape = { 'type' => 'allowed_tools', 'tools' => [] }

    assert_equal shape, chat_completions(shape)['tool_choice']
    assert_raises(L::UnsupportedParameterError) { P::Gemini.new.check_options!(:chat, request(shape)) }
  end

  def test_the_ir_round_trips
    choice = L::ToolChoice.coerce(:search, parallel: false)

    assert_equal({ 'mode' => 'tool', 'name' => 'search', 'parallel' => false }, choice.to_h)
    assert_equal choice, L::ToolChoice.from_h(JSON.parse(choice.to_json))
    assert_equal choice, L::ToolChoice.recognize(choice.to_h)
  end
end
