# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'cosmos/llm/test_helper'

# Tools for the interaction tests.
module ChatToolInteractionHelpers
  include Cosmos::Llm::TestHelper

  L = Cosmos::Llm

  # A tool that runs a block of the chat it is in.
  class Probe
    def initialize(name, exclusive: false, &action)
      @name = name
      @exclusive = exclusive
      @action = action
    end

    def to_anthropic_schema = { name: @name, description: 'Probes', input_schema: { type: 'object' } }

    def exclusive? = @exclusive

    def call(_input) = @action ? @action.call : "#{@name} done"
  end

  def teardown
    clear_replies
    super
  end

  def results(chat) = chat.messages.select(&:tool_result?).map(&:text)

  def wire_results(request) = request.messages.flat_map(&:tool_results)
end

# A context budget and a forced tool choice on a fallback request.
class TestChatBudgetOnFallback < Minitest::Test
  include ChatToolInteractionHelpers

  def setup
    @script = stub_replies(error(L::RateLimitError, retry_after: 30), reply('from the fallback'))
    @chat = L.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test')
             .with_tools(Probe.new('dump')).with_tool_options(choice: :required)
             .with_context_budget(per_result: 500).with_fallbacks('gpt-4o-mini')
    history.each { |message| @chat.add_message(message) }
    @chat.complete
  end

  # A turn whose one call returned about 300 KB.
  def history
    [L::Message.user('go'), L::Message.new(role: :assistant, content: [L::Block::ToolUse.new(id: 'c1', name: 'dump')]),
     L::Message.tool_result('c1', "#{'line of output' * 10}\n" * 2_000)]
  end

  def test_the_fallback_request_carries_the_fitted_history
    failed, fallback = @script.requests

    assert_equal %w[gpt-4o gpt-4o-mini], [failed.model, fallback.model]
    assert_operator wire_results(fallback).first.text.length, :<=, 2_000
    assert_equal wire_results(failed), wire_results(fallback)
    assert_operator results(@chat).first.length, :>, 100_000
  end

  def test_the_fallback_request_relaxes_the_forced_choice_after_tool_results
    assert_equal [L::ToolChoice.new(mode: :auto)] * 2, @script.requests.map(&:tool_choice)
  end
end

# Cancelling a chat while its tools run on the pool.
class TestChatCancelInThePool < Minitest::Test
  include ChatToolInteractionHelpers

  def setup
    stub_replies(reply(tool_call('slow'), tool_call('stop'), tool_call('after')), reply('unused'))
    @chat = L.chat(provider: :openai, model: 'gpt-4o', api_key: 'sk-test')
    @after = 0
    @chat.with_tools(*tools).with_tool_options(concurrency: :threads)
    @error = assert_raises(L::CancelledError) { @chat.ask('go') }
    clear_replies
  end

  # +slow+ runs beside +stop+, which cancels the chat; +after+ is
  # exclusive, so it would start only once both are done.
  def tools
    chat = @chat
    stop = Probe.new('stop') { chat.cancel('enough') && L::CancelToken.check! }
    [Probe.new('slow') { sleep(0.05) && 'slow done' }, stop,
     Probe.new('after', exclusive: true) { (@after += 1) && 'after done' }]
  end

  def test_finished_calls_keep_their_results_and_the_rest_are_closed
    assert_equal ['slow done', L::ChatCancel::CANCELLED_RUNNING, L::ChatCancel::CANCELLED_NOT_RUN], results(@chat)
    assert_equal 0, @after, 'the call after the cancel never started'
  end

  def test_the_history_is_valid_and_the_turn_cancelled
    assert_nil L::History.validate!(@chat.messages)
    assert_equal [:cancelled, 'enough'], [@chat.phase, @error.message]
  end
end
