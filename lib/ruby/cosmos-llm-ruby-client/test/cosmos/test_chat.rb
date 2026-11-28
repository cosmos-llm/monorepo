# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'webmock/minitest'

# Replies and request capture for the chat tests: an OpenAI and an
# Anthropic endpoint answered from queues.
module ChatTestHelpers
  OPENAI = 'https://api.openai.com/v1/chat/completions'
  ANTHROPIC = 'https://api.anthropic.com/v1/messages'
  Message = Cosmos::Llm::Message
  Chat = Cosmos::Llm::Chat

  def setup
    @bodies = []
  end

  def openai_usage(prompt, completion)
    { 'prompt_tokens' => prompt, 'completion_tokens' => completion, 'total_tokens' => prompt + completion }
  end

  def openai_reply(message, finish, usage)
    { 'id' => 'c1', 'model' => 'gpt-4o', 'object' => 'chat.completion', 'usage' => usage,
      'choices' => [{ 'index' => 0, 'finish_reason' => finish, 'message' => message }] }
  end

  def openai_text(text, tokens: [3, 2])
    openai_reply({ 'role' => 'assistant', 'content' => text }, 'stop', openai_usage(*tokens))
  end

  def openai_call(name, args, id: 'call_1')
    call = { 'id' => id, 'type' => 'function', 'function' => { 'name' => name, 'arguments' => JSON.generate(args) } }
    openai_reply({ 'role' => 'assistant', 'content' => nil, 'tool_calls' => [call] }, 'tool_calls',
                 openai_usage(5, 1))
  end

  def anthropic_text(text)
    { 'id' => 'msg_1', 'type' => 'message', 'role' => 'assistant', 'model' => 'claude-sonnet-4-6',
      'content' => [{ 'type' => 'text', 'text' => text }], 'stop_reason' => 'end_turn',
      'usage' => { 'input_tokens' => 7, 'output_tokens' => 4 } }
  end

  # Answers +url+ with +replies+ in order, recording each request body.
  def serve(url, *replies)
    queue = replies.dup
    stub_request(:post, url).to_return do |request|
      @bodies << JSON.parse(request.body)
      { status: 200, body: JSON.generate(queue.shift), headers: { 'Content-Type' => 'application/json' } }
    end
  end

  def openai_chat(**options)
    Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test', **options)
  end

  def sent_roles(body) = body['messages'].map { |m| m['role'] }
end

# The conversation object: history, sticky settings and usage.
class TestChat < Minitest::Test
  include ChatTestHelpers

  def test_ask_returns_a_message_and_keeps_the_history
    serve(OPENAI, openai_text('4'), openai_text('6'))
    chat = openai_chat

    reply = chat.ask('2+2?')
    chat.ask('3+3?')

    assert_instance_of Message, reply
    assert_equal '4', reply.text
    assert_equal %i[user assistant user assistant], chat.messages.map(&:role)
  end

  def test_instructions_lead_every_request_but_stay_out_of_the_history
    serve(OPENAI, openai_text('4'), openai_text('6'))
    chat = openai_chat.with_instructions('Be terse.')
    chat.ask('2+2?')
    chat.ask('3+3?')

    assert_equal({ 'role' => 'system', 'content' => 'Be terse.' }, @bodies.last['messages'].first)
    assert_equal %w[user assistant user assistant], chat.messages.map(&:role).map(&:to_s)
  end

  def test_extra_instructions_are_sent_but_never_saved
    serve(OPENAI, openai_text('4'), openai_text('6'))
    calls = 0
    chat = openai_chat.with_instructions('Be terse.').with_extra_instructions(:index) { "Index #{calls += 1}." }
    chat.ask('2+2?')
    chat.ask('3+3?')

    assert_equal "Be terse.\n\nIndex 2.", @bodies.last['messages'].first['content']
    refute_includes chat.to_json, 'Index', 'neither in the messages nor in the saved state'
  end

  def test_extra_instructions_are_replaced_by_key_and_removed_with_nil
    chat = openai_chat.with_instructions('Be terse.').with_extra_instructions(:index, 'A.')
    assert_equal "Be terse.\n\nB.", chat.with_extra_instructions(:index, 'B.').system_prompt
    assert_equal 'Be terse.', chat.with_extra_instructions(:index, nil).system_prompt
    assert_equal 'Only.', openai_chat.with_extra_instructions(:a, 'Only.').system_prompt
    assert_nil openai_chat.system_prompt
  end

  def test_settings_stick
    serve(OPENAI, openai_text('a'), openai_text('b'))
    chat = openai_chat.with_temperature(0.1).with_top_p(0.5).with_stop(['END'])
    chat.ask('x')
    chat.ask('y')

    assert_equal([[0.1, 0.5, ['END']]] * 2, @bodies.map { |b| b.values_at('temperature', 'top_p', 'stop') })
  end

  def test_usage_is_summed
    serve(OPENAI, openai_text('a', tokens: [3, 2]), openai_text('b', tokens: [10, 1]))
    chat = openai_chat
    chat.ask('x')
    chat.ask('y')

    assert_equal [13, 16], [chat.usage.prompt_tokens, chat.usage.total_tokens]
  end

  def test_streaming_ask_yields_chunks_and_records_the_message
    stub_request(:post, OPENAI).to_return(status: 200, body: sse_body,
                                          headers: { 'Content-Type' => 'text/event-stream' })
    chat = openai_chat
    text = +''

    reply = chat.ask('hi') { |chunk| text << chunk.text }

    assert_equal 'Hello', text
    assert_same reply, chat.messages.last
    assert_equal 4, chat.usage.total_tokens
  end

  def test_truncate_to_drops_the_tail_and_keeps_usage
    serve(OPENAI, openai_text('a'), openai_text('b'))
    chat = openai_chat
    chat.ask('first')
    chat.ask('second')
    spent = chat.usage

    assert_equal 'second', chat.truncate_to(2).text
    assert_equal 2, chat.messages.size
    assert_equal spent, chat.usage
  end

  def test_truncate_to_needs_a_user_message
    chat = openai_chat.add_message(Message.user('a')).add_message(Message.assistant('b'))

    error = assert_raises(Cosmos::Llm::HistoryError) { chat.truncate_to(1) }
    assert_equal :not_user_message, error.kind
  end

  def test_rewind_to_cuts_anywhere_that_leaves_a_valid_history
    chat = tool_turn_chat

    assert_equal %i[assistant tool], chat.rewind_to(1).map(&:role)
    assert_equal ['a'], chat.messages.map(&:text)
  end

  def test_rewind_to_refuses_to_leave_a_call_without_its_result
    chat = tool_turn_chat

    error = assert_raises(Cosmos::Llm::HistoryError) { chat.rewind_to(2) }
    assert_equal :dangling_tool_use, error.kind
    assert_equal 3, chat.messages.size
  end

  private

  def tool_turn_chat
    call = Message.assistant([Cosmos::Llm::Block::ToolUse.new(id: 'c1', name: 'echo', input: {})])
    openai_chat.add_message(Message.user('a')).add_message(call).add_tool_result('c1', 'ok')
  end

  def sse_body
    events = [
      { 'choices' => [{ 'index' => 0, 'delta' => { 'content' => 'He' } }] },
      { 'choices' => [{ 'index' => 0, 'delta' => { 'content' => 'llo' }, 'finish_reason' => 'stop' }] },
      { 'choices' => [], 'usage' => openai_usage(2, 2) }
    ]
    "#{events.map { |e| "data: #{JSON.generate(e)}\n\n" }.join}data: [DONE]\n\n"
  end
end

# Switching model and provider mid-conversation.
class TestChatModelSwitch < Minitest::Test
  include ChatTestHelpers

  def three_turns
    serve(OPENAI, openai_text('one'), openai_text('three'))
    serve(ANTHROPIC, anthropic_text('two'))
    chat = openai_chat.with_instructions('Count.')
    chat.ask('1?')
    chat.with_model('claude-sonnet-4-6', provider: :anthropic, api_key: 'sk-ant').ask('2?')
    chat.with_model('gpt-4o', provider: :openai, api_key: 'sk-test').ask('3?')
    chat
  end

  def test_three_turns_across_two_providers
    chat = three_turns

    assert_equal %w[one two three], chat.messages.select { |m| m.role == :assistant }.map(&:text)
    assert_equal %w[system user assistant user assistant user], sent_roles(@bodies[2])
    Chat.validate_history(chat.messages)
  end

  def test_the_anthropic_turn_gets_its_own_shape
    anthropic = three_turns && @bodies[1]

    assert_equal %w[claude-sonnet-4-6 Count.], anthropic.values_at('model', 'system')
    assert_equal %w[user assistant user], sent_roles(anthropic)
  end

  def test_with_model_on_the_same_provider_keeps_the_client
    serve(OPENAI, openai_text('ok'))
    chat = openai_chat
    client = chat.client
    chat.with_model('gpt-4o-mini').ask('hi')

    assert_same client, chat.client
    assert_equal 'gpt-4o-mini', @bodies.last['model']
  end

  def test_provider_switch_keeps_egress_policy_and_transport
    policy = Cosmos::Llm::Egress::Policy.allowlist.allow_base_url('https://api.openai.com/v1')
    chat = openai_chat(egress_policy: policy, timeout: 7).with_model('claude-sonnet-4-6', provider: :anthropic)

    assert_equal [:anthropic, policy], [chat.provider, chat.client.egress_policy]
    assert_equal 7, chat.client.provider.transport.timeout
    assert_raises(Cosmos::Llm::Egress::DeniedError) { chat.ask('hi') }
  end
end

# Persistence and the before_request hook.
class TestChatStateAndHooks < Minitest::Test
  include ChatTestHelpers

  def test_to_h_from_h_continues_with_an_identical_request
    serve(OPENAI, openai_text('first'), openai_text('second'), openai_text('second'))
    chat = configured_chat
    restored = restore(chat.tap { |c| c.ask('one') })

    [chat, restored].each { |c| c.ask('two') }

    assert_equal(*@bodies.drop(1))
    assert_equal chat.to_h, restored.to_h
  end

  def configured_chat = openai_chat.with_instructions('Hi.').with_max_tokens(50).with_params(user: 'u-1')

  def restore(chat) = Chat.from_h(JSON.parse(JSON.generate(chat.to_h)), api_key: 'sk-test')

  def test_params_are_sent_verbatim
    serve(OPENAI, openai_text('ok'))
    openai_chat.with_params(user: 'u-1').with_params(seed: 3).ask('hi')

    assert_equal ['u-1', 3], @bodies.last.values_at('user', 'seed')
  end

  def test_state_round_trips
    chat = openai_chat.with_instructions('x').with_tools({ name: 'add', input_schema: { type: 'object' } })
    chat.add_message(Message.user('hi'))

    assert_equal chat.state, Cosmos::Llm::ChatState.from_h(JSON.parse(chat.to_json))
    assert_equal 1, chat.to_h['v']
  end

  def test_from_h_rejects_a_newer_version
    assert_raises(ArgumentError) { Cosmos::Llm::ChatState.from_h('v' => 99, 'provider' => 'openai') }
  end

  def test_before_request_mutation_reaches_the_wire
    serve(OPENAI, openai_text('ok'))
    openai_chat.before_request { |body| body['metadata'] = { 'trace' => 't1' } }.ask('hi')

    assert_equal({ 'trace' => 't1' }, @bodies.last['metadata'])
  end

  def test_before_request_cannot_slip_past_the_egress_policy
    serve(OPENAI, openai_text('ok'))
    policy = Cosmos::Llm::Egress::Policy.allowlist.allow_base_url('https://api.openai.com/v1').allow_model('gpt-4o')
    chat = openai_chat(egress_policy: policy).before_request { |body| body['model'] = 'gpt-5' }

    assert_raises(Cosmos::Llm::Egress::DeniedError) { chat.ask('hi') }
    assert_empty @bodies
  end
end

# Tools on a chat: schemas lowered per protocol, handlers run, and calls
# left to the caller when there is no handler.
class TestChatTools < Minitest::Test
  include ChatTestHelpers

  # A tool object: a schema and a +call+.
  class Adder
    def to_anthropic_schema
      { name: 'add', description: 'Adds two numbers',
        input_schema: { type: 'object', properties: { a: { type: 'number' }, b: { type: 'number' } } } }
    end

    def call(input) = (input['a'] + input['b']).to_s
  end

  def test_handlers_run_and_the_model_is_asked_again
    serve(OPENAI, openai_call('add', { 'a' => 2, 'b' => 2 }), openai_text('4'))
    chat = openai_chat.with_tools(Adder.new)

    assert_equal '4', chat.ask('2+2?').text
    assert_equal %i[user assistant tool assistant], chat.messages.map(&:role)
    assert_equal '4', chat.messages[2].text
  end

  def test_the_result_answers_the_call_on_the_wire
    serve(OPENAI, openai_call('add', { 'a' => 2, 'b' => 2 }), openai_text('4'))
    openai_chat.with_tools(Adder.new).ask('2+2?')

    _user, assistant, tool = @bodies.last['messages']
    call_id = assistant['tool_calls'].first['id']
    assert_equal({ 'role' => 'tool', 'tool_call_id' => call_id, 'content' => '4' },
                 tool.slice('role', 'tool_call_id', 'content'))
  end

  def test_tools_are_lowered_for_chat_completions
    serve(OPENAI, openai_text('ok'))
    openai_chat.with_tools(Adder.new).ask('hi')

    tool = @bodies.last['tools'].first
    assert_equal %w[function add], [tool['type'], tool.dig('function', 'name')]
  end

  def test_tools_are_lowered_for_anthropic
    serve(ANTHROPIC, anthropic_text('ok'))
    Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6', api_key: 'k').with_tools(Adder.new).ask('hi')

    tool = @bodies.last['tools'].first
    assert_equal 'add', tool['name']
    assert tool.key?('input_schema')
  end

  def test_a_schema_only_tool_is_left_to_the_caller
    serve(OPENAI, openai_call('lookup', { 'q' => 'x' }), openai_text('found'))
    chat = openai_chat.with_tools({ type: 'function', function: { name: 'lookup', parameters: { type: 'object' } } })

    call = chat.ask('find x').tool_calls.first
    refute Cosmos::Llm::History.valid?(chat.messages)
    assert_equal 'found', chat.add_tool_result(call.id, 'x is 1').complete.text
  end

  def test_a_failing_tool_is_reported_to_the_model
    serve(OPENAI, openai_call('add', { 'a' => 1 }), openai_text('sorry'))
    chat = openai_chat.with_tools(Adder.new)
    chat.ask('1+?')

    result = chat.messages[2].tool_results.first
    assert result.is_error
    assert_match(/NoMethodError|TypeError/, result.text)
  end

  def test_max_steps_caps_the_tool_rounds
    serve(OPENAI, openai_call('add', { 'a' => 1, 'b' => 1 }), openai_call('add', { 'a' => 1, 'b' => 1 }, id: 'c2'))
    chat = openai_chat(max_steps: 2).with_tools(Adder.new)

    assert chat.ask('loop').tool_call?
    assert_equal 2, @bodies.size
  end

  def test_with_tools_replace
    chat = openai_chat.with_tools(Adder.new).with_tools({ name: 'other' }, replace: true)
    assert_equal(['other'], chat.tools.map { |t| t['name'] })
  end

  # A toolset whose tools can change between requests.
  class Toolset
    attr_accessor :tools

    def initialize(*tools) = @tools = tools
  end

  def offered_names = @bodies.last.fetch('tools', []).map { |t| t.dig('function', 'name') }

  def test_a_toolset_is_offered_and_run
    serve(OPENAI, openai_call('add', { 'a' => 1, 'b' => 2 }), openai_text('3'))
    chat = openai_chat.with_toolset(:math, Toolset.new(Adder.new))

    assert_equal '3', chat.ask('1+2?').text
    assert_equal ['add'], offered_names
  end

  def test_a_toolset_is_kept_out_of_state
    serve(OPENAI, openai_text('ok'))
    chat = openai_chat.with_toolset(:math, Toolset.new(Adder.new))
    chat.ask('hi')

    assert_empty chat.tools
    refute_includes chat.to_json, 'Adds two numbers'
  end

  def test_a_toolset_that_empties_offers_nothing
    serve(OPENAI, openai_text('ok'))
    openai_chat.with_toolset(:math, Toolset.new).ask('hi')

    assert_empty offered_names
  end

  def test_a_with_tools_tool_wins_over_a_toolset_tool
    serve(OPENAI, openai_text('ok'))
    other = Class.new(Adder) { def to_anthropic_schema = super.merge(description: 'from the toolset') }.new
    openai_chat.with_tools(Adder.new).with_toolset(:x) { [other] }.ask('hi')

    assert_equal(['Adds two numbers'], @bodies.last['tools'].map { |t| t.dig('function', 'description') })
  end

  def test_nil_removes_a_toolset
    serve(OPENAI, openai_text('ok'))
    openai_chat.with_toolset(:x) { [Adder.new] }.with_toolset(:x, nil).ask('hi')

    assert_empty offered_names
  end

  def test_a_call_runs_on_the_tool_its_request_offered
    serve(OPENAI, openai_call('add', { 'a' => 2, 'b' => 2 }), openai_text('4'))
    toolset = Toolset.new(Adder.new)
    chat = openai_chat.with_toolset(:math, toolset)
    chat.generate
    toolset.tools = []

    chat.complete
    assert_equal '4', chat.messages[2].text
  end
end

# The history invariants, as Rust's validate_history has them.
class TestChatValidateHistory < Minitest::Test
  Message = Cosmos::Llm::Message
  History = Cosmos::Llm::History

  def call(*ids)
    Message.assistant(ids.map { |id| Cosmos::Llm::Block::ToolUse.new(id: id, name: 'echo', input: {}) })
  end

  def test_accepts_parallel_results
    assert History.valid?([Message.user('hi'), call('a', 'b'), Message.tool_result('b', 'x'),
                           Message.tool_result('a', 'y'), Message.assistant('done')])
  end

  def test_rejects_a_dangling_call
    error = assert_raises(Cosmos::Llm::HistoryError) { History.validate!([Message.user('hi'), call('a')]) }
    assert_equal [:dangling_tool_use, 1], [error.kind, error.index]
  end

  def test_rejects_a_call_answered_too_late
    msgs = [Message.user('hi'), call('a'), Message.user('again'), Message.tool_result('a', 'x')]
    assert_equal :dangling_tool_use, assert_raises(Cosmos::Llm::HistoryError) { History.validate!(msgs) }.kind
  end

  def test_rejects_an_orphan_result
    error = assert_raises(Cosmos::Llm::HistoryError) do
      History.validate!([Message.user('hi'), Message.tool_result('z', 'x')])
    end
    assert_equal :orphan_tool_result, error.kind
  end
end

# Client#clone_with and Client#reply, which Chat builds on.
class TestClientCloneWithAndReply < Minitest::Test
  include ChatTestHelpers

  def test_clone_with_honours_a_passed_model
    client = Cosmos::Llm::Client.new(:openai, model: 'gpt-4o', api_key: 'sk-test')

    assert_equal 'gpt-4o-mini', client.clone_with(model: 'gpt-4o-mini').model
    assert_equal 'gpt-4o', client.clone_with.model
  end

  def test_clone_with_keeps_provider_options_on_the_same_provider_only
    client = Cosmos::Llm::Client.new(:openai, api_key: 'sk-test')

    assert_equal 'sk-test', client.clone_with.provider.api_key
    refute_equal 'sk-test', client.clone_with(provider: :anthropic).provider.api_key
  end

  def test_reply_returns_a_message
    serve(OPENAI, openai_text('hi there'))
    client = Cosmos::Llm::Client.new(:openai, model: 'gpt-4o', api_key: 'sk-test')

    reply = client.reply(messages: [Message.user('hi')])

    assert_equal 'hi there', reply.text
    assert_equal 5, reply.meta[:usage].total_tokens
  end
end
