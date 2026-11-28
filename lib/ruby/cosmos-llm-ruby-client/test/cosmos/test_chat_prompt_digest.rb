# frozen_string_literal: true

require_relative '../test_helper'
require 'cosmos/llm/test_helper'

# Chat#report_prompt_digest and #with_prompt_plan (1101 item 5), with a
# stand-in for the context gem's PlanDigest.
class TestChatPromptDigest < Minitest::Test
  include Cosmos::Llm::TestHelper

  L = Cosmos::Llm
  HIT = { 'status' => 'hit' }.freeze
  CHANGED = { 'status' => 'miss', 'reason' => 'changed' }.freeze

  # A PlanDigest stand-in: the whole hash, and a diff that names nothing.
  Digest = Struct.new(:whole) do
    def self.from_h(hash) = new(hash['whole'])

    def to_h = { 'whole' => whole, 'sections' => [{ 'kind' => 'base', 'label' => 'base', 'hash' => whole }] }

    def diff(previous) = previous.whole == whole ? HIT : CHANGED
  end

  # A PromptPlan stand-in.
  Plan = Struct.new(:text) do
    def render = text

    def digest = Digest.new(text.sum.to_s(16))
  end

  def setup
    @events = []
    @subscription = L.subscribe('prompt_digest') { |event| @events << event }
  end

  def teardown
    L.unsubscribe(@subscription)
    clear_replies
    L::Instrumentation.reset!
    super
  end

  def chat = L.chat(provider: :scripted, model: 'gpt-4o')

  def report(chat, *wholes) = wholes.map { |w| chat.report_prompt_digest(Digest.new(w)) }

  def test_the_first_digest_is_a_new_session_then_drift_is_against_the_last
    c = chat

    assert_equal [L::ChatPromptDigest::NEW_SESSION, HIT, CHANGED], report(c, 'a', 'a', 'b')
    assert_equal([HIT, CHANGED], @events.drop(1).map { |e| e.payload.drift })
    assert_equal [[c.id], 'b'], [@events.map { |e| e.context['chat_id'] }.uniq, c.prompt_digest.whole]
  end

  def test_a_chat_with_history_and_no_digest_has_no_previous
    stub_replies('hi')
    c = chat
    c.ask('hello')

    assert_equal [L::ChatPromptDigest::NO_PREVIOUS], report(c, 'a')
  end

  def test_a_saved_digest_is_compared_with
    restored = L::Chat.from_h(chat.to_h)

    assert_equal HIT, restored.report_prompt_digest(Digest.new('a'), previous: Digest.new('a').to_h)
  end

  def test_with_prompt_plan_sets_the_instructions_and_sends_no_prompt_text
    c = chat.with_prompt_plan(Plan.new('You are a secret-keeping assistant.'))

    assert_equal ['You are a secret-keeping assistant.', 1], [c.settings.instructions, @events.size]
    refute_includes @events.last.to_h.to_json, 'secret'
  end

  def test_the_payload_is_the_digest_and_drift_hashes
    c = chat.with_prompt_plan(Plan.new('base'))
    payload = L::Instrumentation::PromptDigestEvent.from_h(@events.last.payload.to_h)

    assert_equal({ 'digest' => c.prompt_digest.to_h, 'drift' => L::ChatPromptDigest::NEW_SESSION }, payload.to_h)
  end
end
