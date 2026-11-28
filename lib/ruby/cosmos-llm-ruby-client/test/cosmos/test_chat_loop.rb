# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'cosmos/llm/test_helper'

# Tools and helpers for the loop-verb tests.
module ChatLoopTestHelpers
  include Cosmos::Llm::TestHelper

  Chat = Cosmos::Llm::Chat

  # A tool that answers with +answer+ (a value or a block of the input),
  # counting its runs.
  class Echo
    attr_reader :runs

    def initialize(name = 'echo', approval: false, &answer)
      @name = name
      @approval = approval
      @answer = answer || ->(input) { "echo #{input['text']}" }
      @runs = 0
    end

    def to_anthropic_schema
      { name: @name, description: 'Echoes', input_schema: { type: 'object', properties: { text: { type: 'string' } } } }
    end

    def approval_required?(_input, _call) = @approval

    def call(input)
      @runs += 1
      @answer.call(input)
    end
  end

  # A tool that returns a task and finishes it on its first resume.
  class Sign
    def to_anthropic_schema = { name: 'sign', description: 'Gets a signature', input_schema: { type: 'object' } }

    def call(_input) = Cosmos::Llm::ToolTask.new(message: 'sent')

    def resume_outcome(_task, _input, _call) = 'signed'
  end

  def teardown
    clear_replies
    super
  end

  # Two tool rounds, then an answer.
  def script_steps
    [reply('looking', Cosmos::Llm::Block::ToolUse.new(id: 'x', name: 'echo', input: { 'text' => 'a' })),
     tool_call('echo', text: 'b'), reply('done')]
  end

  def new_chat(*tools, **options)
    Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test', **options).with_tools(*tools)
  end

  def reload(chat, *tools)
    Chat.from_h(JSON.parse(JSON.generate(chat.to_h)), api_key: 'sk-test').with_tools(*tools)
  end

  # The transcript with tool-use ids numbered in order, so transcripts of
  # two chats (whose ids are random) can be compared.
  def transcript(chat)
    json = JSON.generate(chat.messages.map(&:to_h))
    ids = json.scan(/"(call_[0-9a-f]+)"/).flatten.uniq
    ids.each_with_index.reduce(json) { |text, (id, i)| text.gsub(%("#{id}"), %("id#{i}")) }
  end
end

# generate / run_tools / step / complete against each other.
class TestChatLoopVerbs < Minitest::Test
  include ChatLoopTestHelpers

  # The transcript {Chat#complete} gives for {#script_steps}.
  def completed
    stub_replies(*script_steps)
    transcript(new_chat(Echo.new).tap { |chat| chat.ask('go') }).tap { clear_replies }
  end

  # A fresh chat on a fresh script, with the user message staged.
  def staged
    @script = stub_replies(*script_steps)
    new_chat(Echo.new).ask_later('go')
  end

  def test_stepping_gives_the_same_transcript_as_complete
    expected = completed
    chat = staged
    moves = []
    moves << chat.messages.last.role while chat.step

    assert_includes expected, '"echo b"'
    assert_equal [expected, :complete], [transcript(chat), chat.phase]
    assert_equal %i[assistant tool assistant tool assistant], moves
  end

  def test_generate_and_run_tools_in_separate_objects_give_the_same_transcript
    expected = completed
    chat = staged
    3.times { chat = reload(reload(chat, Echo.new).tap(&:generate), Echo.new).run_tools }

    assert_equal [expected, 3], [transcript(chat), @script.requests.size]
  end

  def test_generate_runs_no_tools
    stub_replies(tool_call('echo', text: 'a'))
    tool = Echo.new
    chat = new_chat(tool).ask_later('go')
    reply = chat.generate

    assert_equal [true, 0, :needs_tools], [reply.tool_call?, tool.runs, chat.phase]
  end

  def test_run_tools_with_nothing_open_does_nothing
    chat = new_chat(Echo.new)

    assert_same chat, chat.run_tools
    assert_empty chat.messages
    assert_nil chat.step
  end

  def test_the_phase_follows_the_transcript
    stub_replies(tool_call('echo', text: 'a'), reply('done'))
    chat = new_chat(Echo.new)
    phases = [chat.phase, chat.ask_later('go').phase, chat.tap(&:generate).phase, chat.run_tools.phase,
              chat.tap(&:generate).phase]

    assert_equal %i[complete needs_generate needs_tools needs_generate complete], phases
    assert_predicate chat, :complete?
  end

  def test_calls_without_a_handler_leave_the_phase_at_tool_calls
    stub_replies(tool_call('lookup'), reply('ok'))
    chat = new_chat({ name: 'lookup', description: 'Looks up', input_schema: { type: 'object' } })
    chat.ask('go')

    assert_equal [%i[tool_calls tool_calls], nil], [[chat.phase, chat.status], chat.step]
    assert_equal 'ok', chat.add_tool_result(chat.pending_tool_calls.first.id, 'found').complete.text
  end

  def test_complete_runs_the_handled_calls_of_a_mixed_turn_and_stops
    lookup = { name: 'lookup', description: 'Looks up', input_schema: { type: 'object' } }
    script = stub_replies(reply(Cosmos::Llm::Block::ToolUse.new(id: 'e', name: 'echo', input: { 'text' => 'a' }),
                                Cosmos::Llm::Block::ToolUse.new(id: 'l', name: 'lookup', input: {})))
    tool = Echo.new
    chat = new_chat(tool, lookup).tap { |c| c.ask('go') }

    assert_equal [1, 1, :tool_calls], [tool.runs, script.requests.size, chat.phase]
    assert_equal ['lookup'], chat.pending_tool_calls.map(&:name)
  end

  def test_max_steps_still_caps_requests
    script = stub_replies(tool_call('echo', text: 'a'), tool_call('echo', text: 'b'))
    tool = Echo.new
    chat = new_chat(tool, max_steps: 2)

    assert chat.ask('go').tool_call?
    assert_equal [2, 1, :needs_tools], [script.requests.size, tool.runs, chat.phase]
  end
end

# Open calls: what may and may not be added while they wait.
class TestChatLoopOpenCalls < Minitest::Test
  include ChatLoopTestHelpers

  def waiting_chat
    @script = stub_replies(tool_call('remove', text: 'x'), reply('removed'))
    new_chat(Echo.new('remove', approval: true)).tap { |chat| chat.ask('remove x') }
  end

  def test_ask_while_a_call_waits_raises_and_leaves_the_history_alone
    chat = waiting_chat
    error = assert_raises(Cosmos::Llm::HistoryError) { chat.ask('never mind') }

    assert_equal :dangling_tool_use, error.kind
    assert_equal chat.pending_tool_calls.first.id, error.id
    assert_equal %i[user assistant], chat.messages.map(&:role)
  end

  def test_ask_later_and_generate_raise_too
    chat = waiting_chat

    assert_raises(Cosmos::Llm::HistoryError) { chat.ask_later('hm') }
    assert_raises(Cosmos::Llm::HistoryError) { chat.generate }
  end

  def test_step_and_run_tools_leave_a_call_that_waits_on_a_person
    chat = waiting_chat

    assert_equal :waiting, chat.phase
    assert_nil chat.step
    assert_equal %i[user assistant], chat.run_tools.messages.map(&:role)
  end

  def test_an_approval_lets_step_run_the_call
    chat = waiting_chat
    chat.approve(chat.pending_approvals.first)

    assert_equal [:needs_tools, 'echo x'], [chat.phase, chat.step.text]
    assert_equal 'removed', chat.step.text
  end

  def test_step_resumes_a_task
    stub_replies(tool_call('sign'), reply('Signed.'))
    chat = new_chat(Sign.new).tap { |c| c.ask('sign it') }

    assert_equal :waiting, chat.phase
    assert_equal 'signed', chat.step.text
    assert_equal :needs_generate, chat.phase
  end

  def aborted_chat
    chat = waiting_chat
    chat.answer(chat.pending_questions.first.id, 'abort').tap(&:complete)
  end

  def test_an_aborted_turn_stays_ended
    chat = aborted_chat

    assert_equal %i[aborted idle], [chat.phase, chat.status]
    assert reload(chat, Echo.new('remove')).complete.tool_call?
  end

  def test_an_aborted_turn_makes_no_request
    reload(aborted_chat, Echo.new('remove')).complete

    assert_equal 1, @script.requests.size
  end
end

# A tool that ends the turn with Cosmos::Llm::ToolHalt.
class TestChatHalt < Minitest::Test
  include ChatLoopTestHelpers

  def halting_tool = Echo.new('file') { |input| Cosmos::Llm::ToolHalt.new("Filed #{input['text']}") }

  def test_a_halt_ends_the_turn_with_no_further_request
    script = stub_replies(tool_call('file', text: 'bug'))
    chat = new_chat(halting_tool)
    result = chat.ask('file a bug')

    assert_equal ['Filed bug', :tool, 1], [result.text, result.role, script.requests.size]
    assert_predicate chat, :halted?
    assert_predicate chat, :complete?
    assert_equal :idle, chat.status
  end

  def test_a_halted_chat_stays_halted_after_a_reload
    stub_replies(tool_call('file', text: 'bug'))
    chat = reload(new_chat(halting_tool).tap { |c| c.ask('file it') }, halting_tool)

    assert_equal :halted, chat.phase
    assert_equal 'Filed bug', chat.complete.text
    assert_nil chat.step
  end

  def test_the_next_message_starts_a_new_turn
    script = stub_replies(tool_call('file', text: 'bug'), reply('Anything else?'))
    chat = new_chat(halting_tool).tap { |c| c.ask('file it') }

    assert_equal 'Anything else?', chat.ask('thanks').text
    assert_equal 2, script.requests.size
    Cosmos::Llm::History.validate!(chat.messages)
  end

  def file_and_remove
    use = ->(id, name) { Cosmos::Llm::Block::ToolUse.new(id: id, name: name, input: { 'text' => id }) }
    @script = stub_replies(reply(use['a', 'file'], use['b', 'remove']))
    new_chat(halting_tool, Echo.new('remove', approval: true)).tap { |c| c.ask('go') }
  end

  def test_a_halt_waits_for_the_rest_of_its_turn
    chat = file_and_remove
    waited = chat.phase
    text = chat.approve(chat.pending_approvals.first).complete.text

    assert_equal [:waiting, 'Filed a', :halted, 1], [waited, text, chat.phase, @script.requests.size]
  end

  def test_a_halt_with_a_hash_is_sent_as_json
    stub_replies(tool_call('file', text: 'x'))
    chat = new_chat(Echo.new('file') { |_| Cosmos::Llm::ToolHalt.new({ 'id' => 7 }) })

    assert_equal '{"id":7}', chat.ask('go').text
  end
end
