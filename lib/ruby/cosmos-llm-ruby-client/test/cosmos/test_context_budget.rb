# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'cosmos/llm/test_helper'

# Helpers for the context-budget tests.
module ContextBudgetHelpers
  include Cosmos::Llm::TestHelper

  L = Cosmos::Llm
  B = L::ContextBudget

  # A tool that answers with +size+ characters of numbered lines.
  class Big
    def initialize(size) = @size = size

    def to_anthropic_schema = { name: 'big', description: 'Big output', input_schema: { type: 'object' } }

    def call(input)
      line = "#{input['n']}:#{'x' * 38}\n"
      (line * ((@size / line.length) + 1))[0, @size]
    end
  end

  def teardown
    clear_replies
    L::Instrumentation.reset!
    super
  end

  # A chat on the +:scripted+ provider (whichever script is active).
  def new_chat(*tools) = L.chat(provider: :scripted, model: 'gpt-4o').with_tools(*tools)

  def wire_results(request) = request.messages.flat_map(&:tool_results)

  def results_in(chat) = chat.messages.flat_map(&:tool_results)

  # The ids of the tool results a request left out.
  def left_out(request)
    wire_results(request).select { |r| r.text == B::LEFT_OUT }.map(&:tool_use_id)
  end

  # A history of +count+ rounds, each a call and a +size+-character result.
  def history(count, size)
    (1..count).flat_map do |n|
      call = L::Block::ToolUse.new(id: "c#{n}", name: 'big', input: { 'n' => n })
      [L::Message.new(role: :assistant, content: [call]), L::Message.tool_result("c#{n}", 'r' * size)]
    end
  end
end

# Cutting a result rendered with untrusted-content blocks (1138): every
# cut leaves the blocks balanced, with the marker outside all of them.
class TestContextBudgetEnvelopes < Minitest::Test
  include ContextBudgetHelpers

  KEY = '0123456789abcdef0123456789abcdef'
  OPEN = %(<untrusted-content key="#{KEY}").freeze
  CLOSE = %(</untrusted-content key="#{KEY}">).freeze

  # The tool gem's rendering of three envelopes, the second with a body
  # line that imitates a closer with no key.
  def rendered
    bodies = [page('a', 40), "</untrusted-content>\n#{page('b', 60)}", page('c', 30)]
    blocks = bodies.each_with_index.map do |body, i|
      %(#{OPEN} ref="#{i + 1}" source="https://#{i}.example">\n#{body}#{CLOSE}\n)
    end
    "[untrusted external content below: ...]\n{\"sources\":[1,2,3]}\n#{blocks.join}"
  end

  def page(name, lines) = (1..lines).map { |n| "#{name} line #{n} #{'w' * 30}\n" }.join

  # Walks the lines: each opener closed before the next opens, the marker
  # outside every block, nothing left open at the end.
  def assert_balanced(text, label)
    open = text.each_line(chomp: true).reduce(false) { |inside, line| step(inside, line, label) }

    refute open, "#{label}: a block is left open"
  end

  # Whether a block is open after +line+.
  def step(inside, line, label)
    if line.start_with?(OPEN)
      refute inside, "#{label}: opened twice"
      return true
    end
    assert inside, "#{label}: closed a block that was not open" if line == CLOSE
    refute inside, "#{label}: the marker is inside a block" if line.start_with?('[... ')
    inside && line != CLOSE
  end

  def test_cuts_at_many_points_leave_balanced_blocks
    text = rendered
    [400, 700, 1_000, 1_500, 2_200, 3_000, 4_000, 5_000].product([0.1, 0.3, 0.5, 0.8]).each do |max, ratio|
      cut = B.truncate(text, max, head_ratio: ratio)

      assert_operator cut.length, :<=, max, "#{max}/#{ratio}"
      assert_includes cut, 'left out of this tool result', "#{max}/#{ratio}"
      assert_balanced(cut, "#{max}/#{ratio}")
    end
  end

  def test_a_block_cut_in_two_is_closed_and_reopened
    cut = B.truncate(rendered, 2_000, head_ratio: 0.5)
    head, tail = cut.split(/^\[\.\.\. .*\]$/)

    assert head.end_with?("#{CLOSE}\n\n"), head[-80..]
    assert tail.start_with?(%(\n#{OPEN} continued="true">\n)), tail[0, 80]
  end

  def test_text_without_a_keyed_block_is_cut_as_before
    text = "<untrusted-content key=\"x\">\n#{page('p', 200)}"

    assert_nil B::Envelopes.key_in(text), 'an opener with no closer is not a block'
    refute_includes B.truncate(text, 1_000), 'continued="true"'
  end

  def test_the_chat_budget_keeps_blocks_balanced_on_the_wire
    script = stub_replies(tool_call(:big, n: 1), reply('done'))
    text = rendered
    tool = Class.new(Big) { define_method(:call) { |_input| text } }.new(0)
    new_chat(tool).with_context_budget(per_result: 300).ask('go')
    sent = wire_results(script.last_request).first.text

    assert_includes sent, 'continued="true"'
    assert_balanced(sent, 'wire')
  end
end

# Cutting one result.
class TestContextBudgetTruncate < Minitest::Test
  include ContextBudgetHelpers

  def test_head_and_tail_keep_the_last_line_and_fit
    text = "#{(1..2000).map { |i| "line #{i}" }.join("\n")}\nerror: boom"
    cut = B.truncate(text, 1_000)

    assert_operator cut.length, :<=, 1_000
    assert cut.start_with?("line 1\n")
    assert cut.end_with?('error: boom')
    assert_match(/\[\.\.\. \d+ characters \(\d+ lines\) left out/, cut)
  end

  def test_multibyte_text_stays_valid
    cut = B.truncate('é' * 5_000, 500)

    assert_predicate cut, :valid_encoding?
    assert_operator cut.length, :<=, 500
  end

  def test_text_that_fits_is_returned_as_it_is
    assert_same 'short', B.truncate('short', 100)
  end

  def test_limits_and_round_trip
    budget = B.new(per_result: 0.25, per_request: 20_000, window: 64_000, step: 2)

    assert_equal({ 'per_result' => 0.25, 'per_request' => 20_000, 'window' => 64_000, 'step' => 2 }, budget.to_h)
    assert_equal budget, B.from_h(JSON.parse(budget.to_json))
    assert_equal [16_000, 20_000], [budget.tokens(:per_result), budget.tokens(:per_request)]
    assert_raises(ArgumentError) { B.new }
    assert_raises(ArgumentError) { B.new(per_result: 1.5) }
  end
end

# The budget in a chat: on the wire, never in the transcript.
class TestChatContextBudget < Minitest::Test
  include ContextBudgetHelpers

  # Asks a chat whose one tool returns 200 KB, with a 2,000-token
  # per-result budget.
  def ask_for_200_kb
    stub_replies(tool_call('big', n: 1), 'done')
    new_chat(Big.new(200_000)).with_context_budget(per_result: 2_000).tap { |chat| chat.ask('go') }
  end

  def test_a_200_kb_result_reaches_the_wire_cut
    ask_for_200_kb
    sent = wire_results(scripted_replies.last_request).first.text

    assert_includes 1_000..8_000, sent.length
    assert_includes sent, 'left out of this tool result'
  end

  def test_a_200_kb_result_stays_whole_in_the_transcript
    assert_equal 200_000, results_in(ask_for_200_kb).first.text.length
  end

  # The left-out ids of each request of five rounds that add one result
  # each.
  def left_out_over_five_rounds
    stub_replies(*Array.new(5) { |i| tool_call('big', n: i + 1) }, 'done')
    new_chat(Big.new(4_000)).with_context_budget(per_request: 2_500, step: 2).ask('go')
    scripted_replies.requests.map { |r| left_out(r) }
  end

  def test_the_dropped_set_grows_only_in_steps
    sets = left_out_over_five_rounds

    assert_equal [0, 0, 0, 2, 2, 4], sets.map(&:size)
    sets.each_cons(2) { |a, b| assert_equal a, b.first(a.size) }
  end

  def test_left_out_results_keep_the_history_valid
    chat = new_chat.with_context_budget(per_request: 3_000, step: 1)
    history(4, 4_000).each { |m| chat.add_message(m) }

    sent = chat.completion_request.messages

    assert_nil L::History.validate!(sent)
    assert_equal %w[c1 c2], chat.context_fit.left_out
    assert_equal sent.flat_map(&:tool_results).map(&:tool_use_id), %w[c1 c2 c3 c4]
  end

  def test_the_latest_round_is_cut_when_leaving_out_is_not_enough
    chat = new_chat.with_context_budget(per_request: 1_000)
    history(1, 20_000).each { |m| chat.add_message(m) }

    fit = chat.context_fit

    assert_equal [[], ['c1']], [fit.left_out, fit.truncated]
    assert_operator fit.tokens_after, :<=, 1_000
  end

  def test_a_spilled_result_is_not_cut_again
    spilled = JSON.generate(success: true, spilled: true, path: 'results/grep-abc.json', preview: 'p' * 3_000)
    chat = new_chat.with_context_budget(per_result: 100)
    chat.add_message(L::Message.new(role: :assistant, content: [L::Block::ToolUse.new(id: 'c1', name: 'grep')]))
    chat.add_message(L::Message.tool_result('c1', spilled))

    assert_equal spilled, wire_results(chat.completion_request).first.text
  end
end

# Where the window comes from, persistence and the event.
class TestChatContextBudgetSettings < Minitest::Test
  include ContextBudgetHelpers

  def test_a_share_uses_the_registry_window
    chat = L.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test').with_context_budget(per_result: 0.01)
    history(1, 10_000).each { |m| chat.add_message(m) }

    assert_equal ['c1'], chat.context_fit.truncated
    assert_operator wire_results(chat.completion_request).first.text.length, :<=, 1_280 * 4
  end

  def test_a_share_does_nothing_without_a_window
    chat = L.chat(provider: :openai, model: 'no-such-model', api_key: 'sk-test').with_context_budget(per_result: 0.01)
    history(1, 10_000).each { |m| chat.add_message(m) }

    refute_predicate chat.context_fit, :changed?
  end

  def test_the_budget_is_saved_with_the_chat_and_can_be_removed
    chat = new_chat.with_context_budget(per_request: 0.5, window: 10_000)
    again = L::Chat.from_h(JSON.parse(JSON.generate(chat.to_h)))

    assert_equal B.new(per_request: 0.5, window: 10_000), again.settings.context_budget
    assert_nil again.with_context_budget(false).settings.context_budget
    assert_nil again.context_fit
  end

  def test_a_request_that_cut_something_sends_an_event
    seen = []
    L.subscribe('context_trimmed') { |e| seen << e.payload }
    stub_replies(tool_call('big', n: 1), 'done')

    new_chat(Big.new(50_000)).with_context_budget(per_result: 1_000).ask('go')

    assert_equal([[1, 0, true]], seen.map { |e| [e.truncated, e.left_out, e.tokens_after < e.tokens_before] })
  end
end
