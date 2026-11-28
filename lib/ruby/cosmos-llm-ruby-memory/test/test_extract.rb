# frozen_string_literal: true

require_relative 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

# The extractor over a real predictor and a scripted client (stub_replies),
# so predict's finish-reason handling is part of the code under test.
class TestExtract < Minitest::Test
  include Cosmos::Llm::TestHelper

  Memory = Cosmos::Llm::Memory
  Extract = Memory::Extract
  ExtractionInput = Extract::ExtractionInput

  def teardown
    Cosmos::Llm::Predict.reset_settings!
    super
  end

  def extractor(**)
    Extract::Extractor.new(client: Cosmos::Llm.new(:scripted), **)
  end

  def entries_reply(*entries, **)
    reply(JSON.generate('entries' => entries), **)
  end

  def draft(kind, name, body = "#{name} matters.")
    { 'type' => kind, 'name' => name, 'body' => body }
  end

  def turn
    ExtractionInput.new(user_message: 'I lead the payments team. Keep replies short.', conversation_id: 'c1')
                   .with_reply('Noted.')
  end

  def store = Memory::MarkdownStore.in_memory('memory')

  def requests = scripted_replies.requests

  # The JSON inputs of the last request's user message.
  def sent_inputs
    message = requests.last.messages.last
    content = message.is_a?(Hash) ? message[:content] || message['content'] : message.content
    JSON.parse(content.to_s[/\{.*\}/m])
  end

  def test_seven_valid_drafts_come_back_and_six_are_kept
    stub_replies entries_reply(*(1..7).map { |i| draft('project', "Project #{i}") })
    attempt = extractor.extract(store, turn)
    assert attempt.succeeded?
    assert_equal 6, attempt.proposed.length
    assert_equal 1, attempt.outcome.dropped.over_cap
    assert_equal 'Project 1', attempt.proposed.first.name
  end

  def test_the_same_turn_extracted_twice_calls_the_model_once
    stub_replies entries_reply(draft('feedback', 'Short replies'))
    ex = extractor
    first = ex.extract(store, turn)
    second = ex.extract(store, turn)
    assert first.succeeded?
    assert_equal :skipped, second.status
    assert_equal :already_extracted, second.outcome.reason
    assert_equal first.key, second.key
    assert_equal 1, requests.length
  end

  def test_without_a_conversation_id_every_call_runs
    stub_replies entries_reply, entries_reply
    ex = extractor
    input = ExtractionInput.new(user_message: 'hello there')
    assert_nil input.key
    2.times { assert ex.extract(store, input).succeeded? }
    assert_equal 2, requests.length
  end

  def test_a_provider_error_does_not_record_the_key_and_the_retry_runs
    stub_replies error(Cosmos::Llm::AuthenticationError, 'bad key'), entries_reply(draft('user', 'Payments lead'))
    ex = extractor
    failed = ex.extract(store, turn)
    assert_equal :failed, failed.status
    assert_equal :model, failed.outcome.failure
    retried = ex.extract(store, turn)
    assert retried.succeeded?
    assert_equal ['Payments lead'], retried.proposed.map(&:name)
    assert_equal :already_extracted, ex.extract(store, turn).outcome.reason
  end

  def test_truncated_and_refused_replies_fail_and_stay_retryable
    stub_replies entries_reply(draft('user', 'X'), finish_reason: 'length'),
                 reply('', finish_reason: 'content_filter'),
                 entries_reply(draft('user', 'Payments lead'))
    ex = extractor
    truncated = ex.extract(store, turn)
    assert_equal :truncated, truncated.outcome.failure
    assert_match(/cut off at the token limit/, truncated.outcome.message)
    assert_equal :refused, ex.extract(store, turn).outcome.failure
    assert ex.extract(store, turn).succeeded?, 'neither failure recorded the key'
    assert_equal 3, requests.length
  end

  def test_an_unparseable_reply_fails_after_the_correction_turn_and_stays_retryable
    stub_replies 'not json at all', 'still not json', entries_reply
    ex = extractor
    failed = ex.extract(store, turn)
    assert_equal :parse, failed.outcome.failure
    assert_equal 2, requests.length, 'one correction turn'
    assert ex.extract(store, turn).succeeded?
  end

  def test_entries_that_are_not_an_array_are_a_parse_failure
    stub_replies reply('{"entries": {"type": "user"}}'), reply('{"entries": 5}')
    failed = extractor.extract(store, turn)
    assert_equal :parse, failed.outcome.failure
  end

  def test_a_code_fenced_json_reply_parses
    fenced = "Here you go:\n```json\n#{JSON.pretty_generate('entries' => [draft('feedback', 'Tabs')])}\n```\n"
    stub_replies reply(fenced, usage: usage(prompt_tokens: 420, completion_tokens: 38))
    attempt = extractor.extract(store, turn)
    assert attempt.succeeded?, attempt.to_h.inspect
    assert_equal ['Tabs'], attempt.proposed.map(&:name)
    assert_equal({ 'prompt_tokens' => 420, 'completion_tokens' => 38 }, attempt.to_h['usage'])
  end

  def test_post_processing_filters_dedupes_and_checks_the_store
    s = store
    s.put(Memory::MemoryEntry.create(:feedback, 'Short replies', 'Keep it short.'), active: false)
    stub_replies entries_reply(
      draft('feedback', 'short replies '), # known, though inactive
      draft('mood', 'Grumpy'),             # unknown type
      draft('profile', 'Role'),            # not an extractor kind
      { 'type' => 'user', 'name' => '', 'body' => 'x' },
      'not an object',
      draft('reference', 'PAY board'),
      draft('reference', 'pay BOARD'),     # repeated
      draft('project', 'Ledger', '   '),   # empty body
      draft('user', 'Secret', 'password is hunter2'),
      { 'type' => 'user', 'name' => 'N' * 100, 'description' => "#{'d' * 199} x", 'body' => ' trimmed ' }
    )
    attempt = extractor(filter: ->(d) { !d.body.include?('password') }).extract(s, turn)
    assert_equal ['PAY board', 'N' * 80], attempt.proposed.map(&:name)
    long = attempt.proposed.last
    assert_equal 'd' * 199, long.description, 'cut, then trimmed at the end'
    assert_equal 'trimmed', long.body
    assert_equal({ 'invalid' => 6, 'repeated' => 1, 'over_cap' => 0, 'known' => 1 }, attempt.outcome.dropped.to_h)
  end

  def test_write_mode_proposes_until_the_config_allows_writes
    s = store
    stub_replies entries_reply(draft('feedback', 'Short replies')), entries_reply(draft('feedback', 'Short replies'))
    ex = extractor(mode: :write)
    proposing = ex.extract(s, turn)
    assert_equal :propose, proposing.mode
    assert_empty s.snapshot.entries

    s.config = Memory::MemoryConfig.new.with_write(true)
    written = ex.extract(s, turn.with_reply('Sure.'))
    assert_equal :write, written.mode
    assert_equal ['feedback_short_replies'], written.written
    entry = s.get('feedback_short_replies')
    assert_equal :llm, entry.source
    refute_nil entry.updated_at
    assert s.snapshot.index.active?('feedback_short_replies')
  end

  def test_names_that_slug_the_same_get_distinct_ids
    s = store
    s.config = Memory::MemoryConfig.new.with_write(true)
    s.put(Memory::MemoryEntry.create(:user, 'Old', 'x').with_id('user_payments_lead'), active: true)
    stub_replies entries_reply(draft('user', 'Payments lead'), draft('user', 'Payments-lead!'))
    attempt = extractor(mode: :write).extract(s, turn)
    assert_equal %w[user_payments_lead_2 user_payments_lead_3], attempt.written
  end

  def test_skips_without_calling_the_model
    stub_replies entries_reply
    s = store
    assert_equal :empty_message, extractor.extract(s, ExtractionInput.new(user_message: "  \n")).outcome.reason
    s.config = Memory::MemoryConfig.new.with_read(false)
    assert_equal :memory_disabled, extractor.extract(s, turn).outcome.reason
    assert_empty requests
  end

  def test_a_broken_config_is_a_store_failure
    s = store
    s.files.write(Memory::CONFIG_FILE, 'nope')
    stub_replies entries_reply
    attempt = extractor.extract(s, turn)
    assert_equal :store, attempt.outcome.failure
    assert_empty requests
  end

  def test_the_payload_carries_existing_memory_and_capped_messages
    s = store
    s.put(Memory::MemoryEntry.create(:feedback, 'Tabs', 'Indent with tabs.'), active: true)
    stub_replies entries_reply, entries_reply
    long = "#{'a' * 5000}  "
    extractor.extract(s, ExtractionInput.new(user_message: long))
    sent = sent_inputs
    assert_equal "### Feedback\n- **Tabs** — (no description)\n  Indent with tabs.", sent['existing_memory']
    assert_equal 'a' * 4000, sent['user_message']
    assert_equal '(none)', sent['assistant_reply']

    extractor.extract(store, ExtractionInput.new(user_message: 'hi').with_reply('  '))
    sent = sent_inputs
    assert_equal '(empty)', sent['existing_memory']
    assert_equal '(none)', sent['assistant_reply']
  end

  def test_every_attempt_reaches_the_observer
    seen = []
    stub_replies entries_reply
    ex = extractor(on_attempt: ->(a) { seen << a.status })
    ex.extract(store, ExtractionInput.new(user_message: ''))
    ex.extract(store, turn)
    ex.extract(store, turn)
    assert_equal %i[skipped succeeded skipped], seen
    assert_equal 'extraction.attempt', Extract::ATTEMPT_EVENT
  end

  def test_the_preview_is_capped
    stub_replies entries_reply
    attempt = extractor.extract(store, ExtractionInput.new(user_message: 'é' * 300))
    assert_equal 'é' * 200, attempt.user_preview
  end

  def test_the_signature_carries_the_admission_test
    sig = Extract.signature
    assert_equal %i[existing_memory user_message assistant_reply], sig.input_fields.keys
    assert_equal %i[entries], sig.output_fields.keys
    assert sig.instructions.start_with?('You extract long-term memory from one turn')
    assert sig.instructions.end_with?('Then return an empty list.')
  end

  def test_admission_score
    fb = Extract::MemoryEntryDraft.new(kind: :feedback, name: 'Tabs', body: 'Use tabs.')
    us = Extract::MemoryEntryDraft.new(kind: :user, name: 'Lead', body: 'Leads.')
    assert_in_delta 1.0, Extract.admission_score([], [])
    assert_in_delta 0.0, Extract.admission_score([fb], [])
    assert_in_delta 1.0, Extract.admission_score([fb], [fb])
    assert_in_delta 0.5, Extract.admission_score([fb, fb], [fb, us])
  end

  def test_the_devset_loads_and_its_labels_are_valid_drafts
    rows = Extract.devset
    assert_operator rows.length, :>=, 8
    assert(rows.any? { |r| r['entries'].empty? }, 'junk turns')
    assert(rows.any? { |r| !r['entries'].empty? }, 'good turns')
    rows.each do |row|
      %w[existing_memory user_message assistant_reply].each { |k| assert_kind_of String, row[k] }
      row['entries'].each do |e|
        d = Extract::MemoryEntryDraft.from_value(e)
        refute_nil d, e.inspect
        assert_includes Extract::DEFAULT_KINDS, d.kind
        assert_equal d, Extract::MemoryEntryDraft.from_h(e)
      end
    end
  end

  def test_the_key_matches_the_rust_recipe
    # Values from the Rust ExtractionInput::key (serde_json + sha2).
    assert_equal '0c677576d3d6da8255a8cedabf39d732c602efaeee36dde21f521a0fe33601d3',
                 ExtractionInput.new(user_message: 'I lead the payments team.', conversation_id: 'conv-1',
                                     assistant_reply: 'Noted.').key
    awkward = ExtractionInput.new(conversation_id: [0x63, 0x01, 0x22, 0x5c, 0x2f].pack('U*'),
                                  user_message: [0xe9, 0x1F600, 0x0a, 0x09, 0x7f, 0x2028].pack('U*'))
    assert_equal 'f82cabe941a3880fb03ce9243f7c1f5deae0c8b23f39bf11702b2f3574881c7a', awkward.key
    assert_nil ExtractionInput.new(user_message: 'x', conversation_id: '').key
  end
end
