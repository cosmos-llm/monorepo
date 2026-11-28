# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'cosmos/llm/test_helper'

# Tools and helpers for the approval, question and task tests.
module ChatInputTestHelpers
  include Cosmos::Llm::TestHelper

  Chat = Cosmos::Llm::Chat
  Decision = Cosmos::Llm::Decision
  HumanInput = Cosmos::Llm::HumanInput
  ChatInput = Cosmos::Llm::ChatInput

  # A tool that counts its runs; it requires approval unless told not to.
  class Remove
    attr_reader :runs

    def initialize(approval: true, name: 'remove')
      @approval = approval
      @name = name
      @runs = 0
    end

    def to_anthropic_schema
      { name: @name, description: 'Removes a path',
        input_schema: { type: 'object', properties: { path: { type: 'string' } } } }
    end

    def approval_required?(_input, _call) = @approval

    def approval_preview(input) = { 'command' => "rm -r #{input['path']}" }

    def approval_hints(input) = { 'destructive' => true, 'paths' => [input['path']] }

    def call(input)
      @runs += 1
      "removed #{input['path']}"
    end
  end

  # A tool that asks before it acts, and counts what it did.
  class Book
    attr_reader :starts, :booked

    def initialize
      @starts = 0
      @booked = []
    end

    def to_anthropic_schema = { name: 'book', description: 'Books a seat', input_schema: { type: 'object' } }

    def call(_input)
      @starts += 1
      seat = HumanInput.ask('Window or aisle?', choices: %w[window aisle])
      return 'no seat chosen' if seat.nil?
      return 'not booked' unless HumanInput.ask("Book #{seat}?", confirm: true)

      @booked << seat
      "booked #{seat}"
    end
  end

  # A tool that returns a task, and finishes it on the second resume.
  class Sign
    attr_reader :resumes

    def initialize = @resumes = 0

    def to_anthropic_schema = { name: 'sign', description: 'Gets a signature', input_schema: { type: 'object' } }

    def call(_input) = Cosmos::Llm::ToolTask.new(message: 'sent', data: { 'envelope' => 'e1' })

    def resume_outcome(task, _input, _call)
      @resumes += 1
      @resumes < 2 ? task.with(message: 'still out') : "signed #{task.data['envelope']}"
    end
  end

  def teardown
    clear_replies
    super
  end

  def new_chat(*tools)
    Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test').with_tools(*tools)
  end

  # The chat through JSON and back, with its tools given again.
  def reload(chat, *tools)
    Chat.from_h(JSON.parse(JSON.generate(chat.to_h)), api_key: 'sk-test').with_tools(*tools)
  end

  def only(list)
    assert_equal 1, list.size, list.inspect
    list.first
  end

  def call_block(name, id) = Cosmos::Llm::Block::ToolUse.new(id: id, name: name, input: { 'path' => name })

  # The error flag and text of the first tool result.
  def result_of(chat) = only(chat.messages[2].tool_results).then { |r| [r.is_error, r.text] }

  def approve_all(chat) = chat.tap { |c| c.pending_approvals.each { |a| c.approve(a) } }

  # A chat whose reply calls +look+ (no approval) and +remove+.
  def look_then_remove(look, *tools)
    @script = stub_replies(reply(call_block('look', 'c1'), call_block('remove', 'c2')), reply('ok'))
    new_chat(look, *tools).tap { |c| c.ask('look, then remove') }
  end

  # A chat that asked to remove +path+ and waits for the approval.
  def waiting_chat(tool, *more, path: 'build')
    @script = stub_replies(tool_call('remove', path: path), *more)
    new_chat(tool).tap { |chat| chat.ask("Remove #{path}") }
  end
end

# Approvals: waiting, reloading, remembering, declining and aborting.
class TestChatApprovals < Minitest::Test
  include ChatInputTestHelpers

  def test_a_call_that_needs_approval_stops_the_chat
    chat = waiting_chat(Remove.new)

    assert chat.waiting?
    assert_equal :waiting, chat.status
    assert_equal 1, @script.requests.size
    assert_equal :approval, only(chat.pending_questions).kind
  end

  def test_the_approval_request_carries_the_preview_and_hints
    approval = only(waiting_chat(Remove.new).pending_approvals)

    assert_equal({ 'command' => 'rm -r build' }, approval.preview)
    assert approval.hints.destructive
    assert_equal ['build'], approval.hints.paths
  end

  def test_an_approval_survives_a_reload_and_the_tool_runs_once
    first = Remove.new
    tool = Remove.new
    restored = approve_all(reload(waiting_chat(first, reply('Removed it.')), tool))

    assert_equal 'Removed it.', restored.complete.text
    assert_equal [0, 1, 2], [first.runs, tool.runs, @script.requests.size]
  end

  def test_the_chat_is_idle_once_the_model_answers
    chat = approve_all(waiting_chat(Remove.new, reply('Removed it.'))).tap(&:complete)

    assert_equal :idle, chat.status
    refute chat.waiting?
  end

  def test_the_decision_is_recorded_in_the_transcript
    chat = reload(approve_all(waiting_chat(Remove.new, reply('ok'))), Remove.new)
    state = chat.messages[1].meta[:call_state]

    assert_equal({ 'type' => 'allow' }, only(state.values)['decision'])
    assert_equal :ready, chat.status
  end

  def test_remember_lets_later_calls_to_the_tool_skip_the_question
    tool = Remove.new
    chat = waiting_chat(tool, tool_call('remove', path: 'b'), reply('Both gone.'))
    chat.approve(only(chat.pending_questions), remember: true)

    assert_equal 'Both gone.', reload(chat, tool).complete.text
    assert_equal 2, tool.runs
  end

  def test_decline_gives_the_model_an_error_result_and_the_loop_goes_on
    chat = waiting_chat(Remove.new, reply('Understood.'), path: '/')
    chat.decline(only(chat.pending_questions).id, reason: 'never the root')

    assert_equal 'Understood.', chat.complete.text
    assert_equal [true, 'Denied by the user: never the root'], result_of(chat)
  end

  def test_calls_that_need_nothing_run_before_the_chat_waits
    look = Remove.new(approval: false, name: 'look')
    chat = look_then_remove(look, Remove.new)

    assert_equal [1, %i[user assistant tool]], [look.runs, chat.messages.map(&:role)]
    assert_equal 'remove', only(chat.pending_approvals).tool
  end

  def test_the_rest_runs_after_the_approval
    look = Remove.new(approval: false, name: 'look')
    chat = approve_all(reload(look_then_remove(look, Remove.new), look, Remove.new))

    assert_equal ['ok', 1], [chat.complete.text, look.runs]
    Cosmos::Llm::History.validate!(chat.messages)
  end

  def test_abort_answers_every_open_call_and_ends_the_turn
    chat = look_then_remove(Remove.new(name: 'look'), Remove.new)
    chat.answer(chat.pending_questions.first.id, 'abort')

    assert_equal [true, 1], [chat.complete.tool_call?, @script.requests.size]
    assert_equal [ChatInput::ABORTED, ChatInput::NOT_RUN], chat.messages.drop(2).map(&:text)
  end

  def test_the_policy_can_deny_without_asking
    tool = Remove.new
    stub_replies(tool_call('remove', path: 'x'), reply('fine'))
    chat = new_chat(tool).with_approval_policy { |req| Decision.deny("#{req.tool} is off") }

    assert_equal 'fine', chat.ask('remove x').text
    assert_equal ['Denied by the user: remove is off', 0], [chat.messages[2].text, tool.runs]
  end

  def test_the_policy_can_ask_for_any_tool
    stub_replies(tool_call('look'), reply('seen'))
    chat = new_chat(Remove.new(approval: false, name: 'look')).with_approval_policy { |_req| true }
    chat.ask('look')

    assert_equal 'look', only(chat.pending_approvals).tool
  end

  def test_unknown_ids_raise
    stub_replies('hi')
    chat = new_chat(Remove.new).tap { |c| c.ask('hello') }

    assert_raises(ArgumentError) { chat.approve('nope') }
    assert_raises(ArgumentError) { chat.answer('nope/1', 'x') }
  end
end

# Single-use approvals: bound to the request digest, never remembered.
class TestChatSingleUseApprovals < Minitest::Test
  include ChatInputTestHelpers

  # A Remove whose approvals are single-use; its preview names a target
  # that can change between the approval and the run.
  class Escalate < Remove
    attr_accessor :target

    def initialize
      super
      @target = 'online'
    end

    def approval_single_use?(_input) = true

    def approval_preview(input) = super.merge('sandbox' => @target)
  end

  def request = Cosmos::Llm::ApprovalRequest.new(call_id: 'c1', tool: 'exec', input: { 'b' => 1, 'a' => 2 })

  def test_the_digest_is_stable
    same = Cosmos::Llm::ApprovalRequest.from_h(JSON.parse(JSON.generate(request.to_h)))

    assert_equal request.digest, same.digest
    assert_match(/\Asha256:\h{64}\z/, request.digest)
  end

  def test_the_digest_covers_the_call_and_the_input
    refute_equal request.digest, request.with(call_id: 'c2').digest
    refute_equal request.digest, request.with(input: { 'a' => 3 }).digest
  end

  def state_of(chat) = chat.messages[1].meta[:call_state].values.first

  def test_an_approval_is_bound_and_used_once
    tool = Escalate.new
    chat = waiting_chat(tool, 'ok')
    digest = chat.pending_approvals.first.digest
    chat.approve(chat.pending_questions.first)

    assert_equal digest, state_of(chat)['approved']
    assert_equal ['ok', 1], [chat.complete.text, tool.runs]
  end

  def test_a_changed_preview_refuses_the_call
    tool = Escalate.new
    chat = waiting_chat(tool, 'ok')
    chat.approve(chat.pending_questions.first)
    tool.target = 'wider'
    chat.complete

    assert_equal 0, tool.runs
    assert_equal [true, ChatInput::CHANGED_AFTER_APPROVAL], result_of(chat)
  end

  def test_remember_raises_and_the_policy_cannot_allow
    chat = waiting_chat(Escalate.new).with_approval_policy(->(_) { :allow })
    id = chat.pending_questions.first.id

    assert chat.waiting?
    assert_raises(ArgumentError) { chat.approve(id, remember: true) }
    assert_raises(ArgumentError) { chat.decide(id, Decision.allow_always(Cosmos::Llm::ApprovalScope.tool('remove'))) }
  end
end

# Questions a tool asks, and tasks it returns.
class TestChatQuestionsAndTasks < Minitest::Test
  include ChatInputTestHelpers

  def asked_chat(tool, *more)
    stub_replies(tool_call('book'), *more)
    new_chat(tool).tap { |chat| chat.ask('Book me a seat') }
  end

  def test_a_question_pauses_the_call
    question = only(asked_chat(Book.new).pending_questions)

    assert_equal [:choice, "#{question.call_id}/1"], [question.kind, question.id]
    assert_equal({ 'type' => 'string', 'enum' => %w[window aisle] }, question.schema)
  end

  def test_an_answer_the_schema_rejects_raises
    chat = asked_chat(Book.new)

    assert_raises(ArgumentError) { chat.answer(only(chat.pending_questions).id, 'middle') }
  end

  # Reloads the chat, answers its one question and completes.
  def answer_after_reload(chat, tool, value)
    question = only(chat.pending_questions)
    reload(chat, tool).answer(question.id, value).tap(&:complete)
  end

  def test_an_answer_runs_the_call_again_to_its_next_question
    tool = Book.new
    chat = answer_after_reload(asked_chat(tool, reply('Booked.')), tool, 'window')

    assert_equal(['Book window?', :confirmation], only(chat.pending_questions).then { |q| [q.prompt, q.kind] })
    assert_equal 2, tool.starts
  end

  def test_the_call_runs_again_from_the_top_with_each_answer
    tool = Book.new
    chat = answer_after_reload(answer_after_reload(asked_chat(tool, reply('Booked.')), tool, 'window'), tool, true)

    assert_equal ['Booked.', 3, %w[window]], [chat.messages.last.text, tool.starts, tool.booked]
    assert_equal 'booked window', chat.messages[2].text
  end

  def test_a_declined_question_makes_ask_return_nil
    chat = asked_chat(Book.new, reply('No seat then.'))
    chat.decline(only(chat.pending_questions), reason: 'later')

    assert_equal 'No seat then.', chat.complete.text
    assert_equal 'no seat chosen', chat.messages[2].text
  end

  def test_a_task_waits_with_nothing_to_ask
    stub_replies(tool_call('sign'), reply('Signed.'))
    chat = new_chat(Sign.new).tap { |c| c.ask('Get it signed') }

    assert chat.waiting?
    assert_empty chat.pending_questions
    assert_equal 'sent', only(chat.pending_tasks.values).message
  end

  # A chat whose sign call was resumed once (the task is still out).
  def resumed_once(tool)
    stub_replies(tool_call('sign'), reply('Signed.'))
    reload(new_chat(tool).tap { |c| c.ask('Get it signed') }, tool).tap(&:complete)
  end

  def test_a_resumed_task_that_is_not_done_keeps_waiting
    assert_equal 'still out', only(resumed_once(Sign.new).pending_tasks.values).message
  end

  def test_a_task_is_resumed_on_each_complete_until_it_finishes
    tool = Sign.new
    chat = reload(resumed_once(tool), tool)

    assert_equal 'Signed.', chat.complete.text
    assert_equal 2, tool.resumes
  end

  def test_ask_outside_a_chat_raises_input_required
    error = assert_raises(Cosmos::Llm::InputRequiredError) { Book.new.call({}) }

    assert_equal 'Window or aisle?', error.request.prompt
    assert_match(/needs input/, error.message)
  end
end

# Instrumentation of calls that wait or are refused.
class TestChatInputEvents < Minitest::Test
  include ChatInputTestHelpers

  def setup
    Cosmos::Llm::Instrumentation.reset!
    Cosmos::Llm.instrumenter = Cosmos::Llm::Instrumentation::Bus.new
    @events = []
    Cosmos::Llm.subscribe { |event| @events << event }
  end

  def teardown
    Cosmos::Llm::Instrumentation.reset!
    super
  end

  def tool_events = @events.select { |e| e.name == 'tool_call' }

  def test_a_waiting_call_sends_no_tool_call_event
    waiting_chat(Remove.new)

    assert_empty tool_events
  end

  def test_a_denied_call_sends_an_error_event
    chat = waiting_chat(Remove.new, reply('ok'))
    chat.decline(only(chat.pending_approvals))
    chat.complete

    assert_equal([:error], tool_events.map { |e| e[:status] })
  end
end

# The IRs, in the Rust serde shapes.
class TestHumanInputIr < Minitest::Test
  GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust-tool/tests/golden', __dir__)
  REQUESTS = [
    { 'id' => 'call_1', 'key' => 'palette', 'kind' => 'choice', 'prompt' => 'Which palette?',
      'schema' => { 'enum' => %w[dusk neon], 'type' => 'string' }, 'scope' => 'conversation', 'on_timeout' => 'abort' },
    { 'id' => 'call_2', 'kind' => 'confirmation', 'prompt' => 'Deploy to staging?', 'schema' => { 'type' => 'boolean' },
      'scope' => 'run', 'timeout_ms' => 30_000, 'on_timeout' => 'default', 'default' => false },
    { 'id' => 'o1', 'kind' => 'oauth_prompt', 'prompt' => 'Sign in to GitHub', 'schema' => nil, 'scope' => 'run',
      'on_timeout' => 'abort', 'detail' => { 'url' => 'https://github.com/login/oauth/authorize' } }
  ].freeze
  ANSWERS = [{ 'type' => 'answered', 'values' => { 'name' => 'atlas' } },
             { 'type' => 'declined', 'reason' => 'not now' }, { 'type' => 'unavailable' }].freeze

  def golden(name) = JSON.parse(File.read(File.join(GOLDEN, name)))

  def test_approval_request_matches_the_rust_golden
    hash = golden('approval_request.json')

    assert_equal hash, Cosmos::Llm::ApprovalRequest.from_h(hash).to_h
  end

  def test_a_foreign_agents_approval_request_keeps_its_origin
    event = golden('backend_event.json').find { |e| e['type'] == 'approval_requested' }
    request = Cosmos::Llm::ApprovalRequest.from_h(event['request'])

    assert_equal event['request'], request.to_h
    assert_equal 'codex', request.origin['id']
  end

  def test_a_native_origin_is_left_off_the_wire
    native = Cosmos::Llm::ApprovalRequest.new(call_id: 'c', tool: 'shell', origin: { 'type' => 'native' })

    assert_nil native.origin
    refute native.to_h.key?('origin')
  end

  def test_decisions_match_the_rust_golden
    list = golden('decision.json')

    assert_equal(list, list.map { |h| Cosmos::Llm::Decision.from_h(h).to_h })
  end

  def test_human_input_requests_in_the_proposed_rust_shape
    assert_equal(REQUESTS, REQUESTS.map { |h| Cosmos::Llm::HumanInputRequest.from_h(h).to_h })
    assert_equal(ANSWERS, ANSWERS.map { |h| Cosmos::Llm::UserAnswer.from_h(h).to_h })
  end

  def test_from_approval_matches_the_rust_builder
    req = Cosmos::Llm::ApprovalRequest.new(call_id: 'c1', tool: 'shell', input: { 'command' => 'ls' })
    q = Cosmos::Llm::HumanInputRequest.from_approval(req)

    assert_equal %w[c1 approval:shell approval], [q.id, q.key, q.kind.to_s]
    assert_equal req, q.approval_request
  end

  def test_schema_digest_ignores_key_order
    digest = ->(schema) { Cosmos::Llm::HumanInputRequest.form('a', 'p', schema).schema_digest }
    a = digest.call({ 'type' => 'string', 'enum' => %w[a b] })

    assert_equal a, digest.call({ 'enum' => %w[a b], 'type' => 'string' })
    refute_equal a, digest.call({ 'type' => 'string', 'enum' => %w[b a] })
    assert_equal 64, a.size
  end
end

# What an ApprovalScope covers.
class TestApprovalScope < Minitest::Test
  Scope = Cosmos::Llm::ApprovalScope
  Hints = Cosmos::Llm::ToolHints

  def test_tool_and_input_scopes
    input = Scope.input('edit', { 'path' => 'a' })

    assert Scope.tool('edit').covers?('edit', {})
    refute Scope.tool('edit').covers?('shell', {})
    assert input.covers?('edit', { path: 'a' })
    refute input.covers?('edit', { 'path' => 'b' })
  end

  def test_path_scopes_need_every_path_under_the_prefix
    path = Scope.path('edit', 'src')

    assert path.covers?('edit', {}, Hints.new(paths: ['src/lib.rs']))
    refute path.covers?('edit', {}, Hints.new(paths: ['srcx/a']))
    refute path.covers?('edit', {})
  end
end
