# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'cosmos/llm/test_helper'

# Tools and helpers for the answer cache, timeout and questionnaire tests.
module HumanInputTestHelpers
  include Cosmos::Llm::TestHelper

  HumanInput = Cosmos::Llm::HumanInput

  # A tool that asks one question, with the options it was built with,
  # and reports who answered.
  class Palette
    attr_reader :runs

    def initialize(name: 'palette', options: %w[dusk neon], **ask)
      @name = name
      @options = options
      @ask = { key: 'palette', **ask }
      @runs = 0
    end

    def to_anthropic_schema = { name: @name, description: 'Picks a palette', input_schema: { type: 'object' } }

    def call(_input)
      @runs += 1
      r = HumanInput.respond('Which palette?', choices: @options, **@ask)
      "#{r.values.inspect} by #{r.responded_by}"
    end
  end

  # A tool that collects a questionnaire.
  class Brief
    QUESTIONS = HumanInput::Questionnaire.new(questions: [
                                                HumanInput::Question.new(id: 'audience', prompt: 'Who is it for?'),
                                                HumanInput::Question.new(id: 'tone', prompt: 'Formal or casual?',
                                                                         schema: { 'enum' => %w[formal casual] })
                                              ])

    def to_anthropic_schema = { name: 'brief', description: 'Collects a brief', input_schema: { type: 'object' } }

    def call(_input) = JSON.generate(HumanInput.collect(QUESTIONS, { 'audience' => 'devs' }))
  end

  def teardown
    clear_replies
    super
  end

  def new_chat(*tools)
    Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test').with_tools(*tools)
  end

  def reload(chat, *tools)
    Cosmos::Llm::Chat.from_h(JSON.parse(JSON.generate(chat.to_h)), api_key: 'sk-test').with_tools(*tools)
  end

  def only(list)
    assert_equal 1, list.size, list.inspect
    list.first
  end

  def results(chat) = chat.messages.select(&:tool_result?).map(&:text)

  # Answers the one question +chat+ waits on.
  def answer_only(chat, value) = chat.answer(only(chat.pending_questions), value)

  # A chat over +tools+ that was asked +text+, with +replies+ scripted.
  def asked_chat(replies, *tools, text: 'pick', **settings)
    stub_replies(*replies)
    chat = new_chat(*tools)
    chat.with_human_input(**settings) unless settings.empty?
    chat.tap { |c| c.ask(text) }
  end
end

# The answer cache: the same question and schema in scope is not asked again.
class TestHumanInputCache < Minitest::Test
  include HumanInputTestHelpers

  def test_the_same_question_is_answered_from_the_transcript
    chat = asked_chat([tool_call('palette'), tool_call('palette'), reply('done')], Palette.new)
    answer_only(chat, 'dusk')

    assert_equal 'done', chat.complete.text
    assert_equal ['"dusk" by user', '"dusk" by cache'], results(chat)
  end

  def test_a_changed_schema_asks_again
    wider = Palette.new(name: 'wider', options: %w[dusk neon noon])
    chat = asked_chat([tool_call('palette'), tool_call('wider'), reply('done')], Palette.new, wider)
    answer_only(chat, 'dusk').complete

    assert_equal %w[dusk neon noon], only(chat.pending_questions).schema['enum']
  end

  def test_a_run_scoped_answer_does_not_reach_the_next_run
    chat = asked_chat([tool_call('palette'), reply('one'), tool_call('palette')], Palette.new)
    answer_only(chat, 'dusk').complete
    chat.ask('again')

    assert chat.waiting?
  end

  def test_a_conversation_scoped_answer_does
    replies = [tool_call('palette'), reply('one'), tool_call('palette'), reply('two')]
    chat = asked_chat(replies, Palette.new(scope: :conversation))
    answer_only(chat, 'neon').complete

    assert_equal 'two', chat.ask('again').text
    assert_equal '"neon" by cache', results(chat).last
  end

  def test_a_shared_cache_answers_project_questions_in_another_chat
    cache = HumanInput::MemoryAnswerCache.new
    replies = [tool_call('palette'), reply('one'), tool_call('palette'), reply('two')]
    answer_only(asked_chat(replies, Palette.new(scope: :project), cache: cache, project: '/repo'), 'dusk').complete
    second = new_chat(Palette.new(scope: :project)).with_human_input(cache: cache, project: '/repo')
    second.ask('pick')

    assert_equal [['"dusk" by cache'], 1], [results(second), cache.size]
  end

  # Asks the palette (answered from the cache), then a question of its own.
  class Combo < Palette
    def to_anthropic_schema = { name: 'combo', description: 'Two questions', input_schema: { type: 'object' } }

    def call(_input)
      ask = Cosmos::Llm::HumanInput
      first = ask.respond('Which palette?', choices: %w[dusk neon], key: 'palette', scope: :conversation)
      "#{first.responded_by} #{ask.ask('Ship it?', confirm: true)}"
    end
  end

  def combo_waiting
    replies = [tool_call('palette'), reply('one'), tool_call('combo'), reply('two')]
    chat = asked_chat(replies, Palette.new(scope: :conversation), Combo.new)
    answer_only(chat, 'dusk').complete
    chat.tap { |c| c.ask('again') }
  end

  def test_a_cache_hit_before_a_pause_is_recorded
    state = combo_waiting.messages.last.meta[:call_state].values.first

    assert_equal({ 'values' => 'dusk', 'responded_by' => 'cache' }, state['responses'].values.first)
  end

  def test_the_recorded_cache_hit_is_used_when_the_call_runs_again
    chat = combo_waiting

    assert_equal 'cache true', results(answer_only(chat, true).tap(&:complete)).last
  end
end

# What happens when nobody answers.
class TestHumanInputTimeouts < Minitest::Test
  include HumanInputTestHelpers

  def setup
    @now = 1_000
  end

  def clock = -> { @now }

  def asked(tool, *more) = asked_chat([tool_call('palette'), *more], tool, clock: clock)

  def defaulting(default = 'neon', timeout_ms: 10) = Palette.new(timeout_ms: timeout_ms, on_timeout: :default,
                                                                 default: default)

  def test_on_timeout_default_resolves_with_the_default
    chat = asked(defaulting(timeout_ms: 500), reply('ok'))

    assert_equal [true, 1_500], [chat.waiting?, chat.input_deadline_ms]
    @now = 1_499

    assert chat.waiting?
    @now = 1_500

    refute chat.waiting?
    assert_equal ['ok', ['"neon" by timeout']], [chat.complete.text, results(chat)]
  end

  def test_on_timeout_skip_resolves_with_nothing
    chat = asked(Palette.new(timeout_ms: 10, on_timeout: :skip), reply('ok'))
    @now += 10
    chat.complete

    assert_equal ['nil by timeout'], results(chat)
  end

  def test_on_timeout_abort_fails_the_call
    chat = asked(Palette.new(timeout_ms: 10), reply('ok'))
    @now += 10
    chat.complete

    assert_match(/HumanInputError: no answer within 10 ms/, only(results(chat)))
  end

  def test_the_deadline_survives_a_reload
    chat = asked(defaulting('dusk'), reply('ok'))
    @now += 10

    assert_equal 'ok', reload(chat, defaulting('dusk')).with_human_input(clock: clock).complete.text
  end

  def test_a_default_timeout_applies_to_questions_without_one
    chat = asked_chat([tool_call('palette'), reply('ok')], Palette.new(default: 'dusk'),
                      clock: clock, default_timeout_ms: 50, on_timeout: :default)
    question = only(chat.pending_questions)

    assert_equal [50, :default], [question.timeout_ms, question.on_timeout]
  end

  def test_an_answer_in_time_wins
    chat = asked(defaulting, reply('ok'))
    answer_only(chat, 'dusk')
    @now += 100
    chat.complete

    assert_equal ['"dusk" by user'], results(chat)
  end

  def test_nobody_available_uses_the_default_or_fails
    stub_replies(tool_call('palette'), tool_call('other'), reply('ok'))
    chat = new_chat(Palette.new(default: 'neon'), Palette.new(name: 'other', key: 'other'))
           .with_human_input(available: false)

    assert_equal 'ok', chat.ask('pick').text
    first, last = results(chat)

    assert_equal '"neon" by default', first
    assert_match(/no one is available/, last)
  end
end

# Collecting several answers, and confirming them once.
class TestQuestionnaire < Minitest::Test
  include HumanInputTestHelpers

  Q = HumanInput::Questionnaire.new(questions: [
                                      HumanInput::Question.new(id: 'name', prompt: 'Project name?',
                                                               schema: { 'type' => 'string' }),
                                      HumanInput::Question.new(id: 'notes', prompt: 'Anything else?', required: false),
                                      HumanInput::Question.new(id: 'size', prompt: 'How big?',
                                                               schema: { 'enum' => %w[s m l] })
                                    ])

  def setup
    @book = HumanInput::Confirmations.new
  end

  def confirm(draft, answers, now, nonce: draft.nonce) = @book.confirm(Q, draft, nonce, answers, now)

  def refusal(draft, answers, now = 1, nonce: draft.nonce)
    assert_raises(HumanInput::ConfirmError) { confirm(draft, answers, now, nonce: nonce) }
  end

  def test_remaining_is_pure_and_orders_required_first
    c = Q.remaining('name' => 'atlas')

    assert_equal %w[size notes], c.remaining.map(&:id)
    assert_equal [%w[name], 'name: atlas', false], [c.answered, c.summary, c.complete]
    assert_equal c, Q.remaining('name' => 'atlas')
    assert Q.remaining('name' => 'a', 'size' => 'm').complete
  end

  def test_confirm_twice_is_idempotent
    draft = Q.draft({ 'name' => 'atlas' }, 0)
    first = confirm(draft, { 'size' => 'm' }, 10)

    assert_equal [48, 15 * 60 * 1000], [draft.nonce.size, draft.expires_at_ms]
    assert_equal first, confirm(draft, { 'size' => 'm' }, 20)
    assert_equal [10, 'atlas'], [first.confirmed_at_ms, first.answers['name']]
  end

  def test_different_answers_conflict
    draft = Q.draft({ 'name' => 'atlas' }, 0)
    confirm(draft, { 'size' => 'm' }, 10)

    assert_equal({ 'type' => 'conflict', 'draft_id' => draft.id }, refusal(draft, { 'size' => 'l' }, 30).to_h)
  end

  def test_confirm_names_what_is_missing_and_can_be_retried
    draft = Q.draft({}, 0)
    error = refusal(draft, { 'size' => 's' })

    assert_equal({ 'type' => 'incomplete', 'missing' => ['name'] }, error.to_h)
    assert_equal 'missing answers: name', error.message
    assert confirm(draft, { 'size' => 's', 'name' => 'x' }, 2)
  end

  def test_confirm_refusals
    draft = Q.draft({}, 0)
    good = { 'name' => 'x', 'size' => 's' }

    assert_equal :mismatch, refusal(draft, {}, nonce: 'nope').type
    assert_equal :unknown, refusal(draft, { 'colour' => 'red' }).type
    assert_equal :invalid, refusal(draft, good.merge('size' => 'xl')).type
    assert_equal :expired, refusal(draft, good, draft.expires_at_ms + 1).type
  end

  def test_confirmations_round_trip
    draft = Q.draft({ 'name' => 'a', 'size' => 's' }, 0)
    done = confirm(draft, {}, 5)
    again = HumanInput::Confirmations.from_h(JSON.parse(JSON.generate(@book.to_h)))

    assert_equal done, again.get(draft.id)
    assert_equal draft, HumanInput::Draft.from_h(JSON.parse(JSON.generate(draft.to_h)))
  end

  def test_collect_asks_each_open_question_in_a_chat
    chat = asked_chat([tool_call('brief'), reply('ok')], Brief.new, text: 'brief me')

    assert_equal 'Formal or casual?', only(chat.pending_questions).prompt
    answer_only(chat, 'casual').complete

    assert_equal({ 'audience' => 'devs', 'tone' => 'casual' }, JSON.parse(only(results(chat))))
  end
end

# The IRs, against the Rust golden files.
class TestHumanInputGoldens < Minitest::Test
  GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust-tool/tests/golden', __dir__)
  L = Cosmos::Llm

  def golden(name) = JSON.parse(File.read(File.join(GOLDEN, "#{name}.json")))

  def test_requests_round_trip
    list = golden('human_input_request')

    assert_equal(list, list.map { |h| L::HumanInputRequest.from_h(h).to_h })
  end

  def test_responses_errors_and_answers_round_trip
    { 'human_input_response' => L::HumanInputResponse, 'input_error' => L::InputError,
      'user_answer' => L::UserAnswer }.each do |name, klass|
      list = golden(name)

      assert_equal(list, list.map { |h| klass.from_h(h).to_h }, name)
    end
  end

  def test_questionnaire_round_trips
    hash = golden('questionnaire')

    assert_equal hash, L::HumanInput::Questionnaire.from_h(hash).to_h
  end

  def test_input_event_parts_round_trip
    requested, resolved, failed = golden('input_event')

    assert_equal requested['request'], L::HumanInputRequest.from_h(requested['request']).to_h
    assert_equal resolved['response'], L::HumanInputResponse.from_h(resolved['response']).to_h
    assert_equal failed['error'], L::InputError.from_h(failed['error']).to_h
  end

  def test_the_golden_invalid_message_is_what_validation_says
    message = golden('input_error').find { |e| e['type'] == 'invalid' }['message']

    assert_equal message, L::HumanInput.validate_answer({ 'type' => 'boolean' }, 'yes')
  end

  SIZE = { 'type' => 'object', 'properties' => { 'size' => { 'type' => 'string', 'enum' => %w[s m] } },
           'required' => ['size'] }.freeze

  def check(schema, value) = L::HumanInput.validate_answer(schema, value)

  def test_validation_reads_as_the_rust_one
    assert_nil check(SIZE, { 'size' => 'm' })
    assert_equal '$: missing required field "size"', check(SIZE, {})
    assert_equal '$.size: must be one of "s", "m"', check(SIZE, { 'size' => 'xl' })
  end

  def test_validation_of_items_const_and_types
    assert_equal '$[1]: expected string, got integer', check({ 'items' => { 'type' => 'string' } }, ['a', 2])
    assert_equal '$.a: must be 1', check({ 'properties' => { 'a' => { 'const' => 1 } } }, { 'a' => 2 })
    assert check({ 'type' => 'integer' }, 1.5)
    assert_nil check({ 'type' => %w[string null] }, nil)
  end

  def test_cache_keys_follow_the_scope
    ids = L::HumanInput::ScopeIds.new(run: 'r1', conversation: 'c1', project: 'p1')
    req = L::HumanInputRequest.confirmation('x', 'ok?')

    assert_equal 'r1', L::HumanInput::CacheKey.for_request(req, ids).scope_id
    key = L::HumanInput::CacheKey.for_request(req.with(scope: :project, key: 'ok'), ids)

    assert_equal %w[p1 ok], [key.scope_id, key.key]
    assert_equal key, L::HumanInput::CacheKey.from_h(key.to_h)
  end

  def test_errors_read_well
    assert_equal 'the user declined to answer: busy', L::InputError.new(type: :declined, reason: 'busy').to_s
    assert_equal 'the user declined to answer', L::InputError.new(type: :declined).to_s
  end
end
