# frozen_string_literal: true

require_relative 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

# Rule distillation over a real predictor and a scripted client
# (stub_replies), and the proposals it hands out.
class TestDistill < Minitest::Test
  include Cosmos::Llm::TestHelper

  Memory = Cosmos::Llm::Memory
  D = Memory::Distill
  P = Cosmos::Llm::Evaluate::Proposals
  Note = D::FeedbackNote

  def teardown
    Cosmos::Llm::Predict.reset_settings!
    super
  end

  def distiller(**) = D::RuleDistiller.new(client: Cosmos::Llm.new(:scripted), **)

  def notes
    [Note.new(id: 'n1', text: 'The hero still says lorem ipsum.'),
     Note.new(id: 'n2', text: 'Placeholder copy again in the footer!'),
     Note.new(id: 'n3', text: 'Make THIS button green.'),
     Note.new(id: 'n4', text: 'Charts need axis labels.')]
  end

  def rules_reply(rules, one_off = [], **)
    reply(JSON.generate('rules' => rules, 'one_off' => one_off), **)
  end

  def empty = Memory::MemorySnapshot.new

  def sent_inputs
    message = scripted_replies.requests.last.messages.last
    content = message.is_a?(Hash) ? message[:content] || message['content'] : message.content
    JSON.parse(content.to_s[/\{.*\}/m])
  end

  def test_a_model_failure_returns_the_heuristic_drafts
    stub_replies error(Cosmos::Llm::ServerError, 'overloaded')
    d = distiller.distill(empty, notes)
    assert d.model.failed?
    assert_equal :model, d.model.failure
    assert_equal 4, d.drafts.length
    assert(d.drafts.all? { |r| r.source == :heuristic })
    assert_equal 'Verify future artifacts satisfy: The hero still says lorem ipsum.', d.drafts[0].check
    assert_equal ['n1'], d.drafts[0].notes
  end

  def test_truncated_and_refused_replies_fall_back_to_heuristics
    rules = [{ 'assertion' => 'No placeholder text', 'notes' => [1, 2] }]
    stub_replies rules_reply(rules, finish_reason: 'length'), reply('', finish_reason: 'content_filter')
    ex = distiller
    { truncated: ex.distill(empty, notes), refused: ex.distill(empty, notes) }.each do |kind, d|
      assert_equal kind, d.model.failure
      assert_equal [:heuristic] * 4, d.drafts.map(&:source), kind
    end
  end

  def test_an_unparseable_reply_falls_back_to_heuristics
    stub_replies 'not json', 'still not json'
    d = distiller.distill(empty, notes)
    assert_equal :parse, d.model.failure
    assert_equal 4, d.drafts.length
  end

  def test_model_drafts_generalize_and_supersede_heuristic_ones
    rules = [{ 'assertion' => 'No placeholder text ships', 'check' => 'No lorem ipsum or TODO copy anywhere.',
               'verified_by' => 'lint', 'notes' => [1, 2] },
             { 'Assertion' => 'Charts need axis labels.', 'Verified By' => 'self-check scorecard' }]
    stub_replies rules_reply(rules, [3], usage: usage(prompt_tokens: 310, completion_tokens: 64))
    d = distiller.distill(empty, notes)
    assert_equal D::ModelPass.succeeded(2, 0), d.model
    assert_equal ['n3'], d.one_off
    assert_equal %i[llm llm], d.drafts.map(&:source)
    assert_equal %w[n1 n2], d.drafts[0].notes
    assert_equal 'lint', d.drafts[0].verified_by
    assert_equal 'Verify future artifacts satisfy: Charts need axis labels.', d.drafts[1].check
    assert_equal({ 'prompt_tokens' => 310, 'completion_tokens' => 64 }, d.to_h['usage'])
  end

  def test_uncovered_notes_keep_their_heuristic_drafts
    stub_replies rules_reply([{ 'assertion' => 'No placeholder text ships', 'notes' => ['1', '#2'] }])
    d = distiller.distill(empty, notes)
    assert_equal([['No placeholder text ships', :llm], ['Make THIS button green.', :heuristic],
                  ['Charts need axis labels.', :heuristic]], d.drafts.map { |r| [r.assertion, r.source] })
  end

  def test_a_reply_without_one_off_is_fine
    stub_replies reply(JSON.generate('rules' => [{ 'assertion' => 'Use sentence case' }]))
    d = distiller.distill(empty, notes.first(1))
    assert d.model.succeeded?
    assert_empty d.one_off
  end

  def test_rule_bodies_parse_tolerantly
    text = "**Assertion:** Every chart has labelled axes\n- Check: both axes carry a title\nVerified by: scorecard"
    r = D::RuleDraft.from_value(text, notes)
    assert_equal ['Every chart has labelled axes', 'both axes carry a title', 'scorecard'],
                 [r.assertion, r.check, r.verified_by]
    bare = D::RuleDraft.from_value('Keep copy under 12 words', notes)
    assert_equal 'Keep copy under 12 words', bare.assertion
    assert_equal 'self-check scorecard', bare.verified_by
    camel = D::RuleDraft.from_value({ 'rule' => 'Use the brand blue', 'verifiedBy' => 'lint', 'from' => '4, 9' }, notes)
    assert_equal 'lint', camel.verified_by
    assert_equal ['n4'], camel.notes, 'out-of-range numbers are ignored'
    assert_nil D::RuleDraft.from_value({ 'check' => 'x' }, notes)
    assert_nil D::RuleDraft.from_value(3, notes)
  end

  def test_invalid_rules_are_counted
    stub_replies rules_reply([{ 'check' => 'no assertion' }, 7, { 'assertion' => 'Use sentence case' }])
    assert_equal D::ModelPass.succeeded(1, 2), distiller.distill(empty, notes.first(1)).model
  end

  def test_merge_prefers_the_model_draft_with_the_same_assertion
    heuristic = D.heuristic_rules([Note.new(id: 'a', text: 'No lorem ipsum.'),
                                   Note.new(id: 'b', text: 'no  LOREM ipsum')])
    assert_equal 1, heuristic.length, 'restated notes share a draft'
    assert_equal %w[a b], heuristic[0].notes
    llm = [D::RuleDraft.new(assertion: 'No Lorem Ipsum!', check: 'c', verified_by: 'v', source: :llm)]
    assert_equal [:llm], D.merge(llm, heuristic).map(&:source)
  end

  def test_notes_and_drafts_are_capped
    many = (0...30).map { |i| Note.new(id: "n#{i}", text: "Distinct complaint number #{i}") }
    d = D::RuleDistiller.heuristic_only.distill(empty, many)
    assert_equal 30 - D::MAX_NOTES, d.notes_dropped.length
    assert_equal 'n24', d.notes_dropped[0]
    assert_equal 8, d.drafts.length
    assert_equal D::MAX_NOTES - 8, d.over_cap
    assert_equal :skipped, d.model.status
  end

  def test_rules_already_in_memory_are_dropped_and_listed_for_the_model
    existing = Memory::MemoryEntry.create(:rule, 'Charts need axis labels', 'Check: axes.')
    stub_replies rules_reply([])
    d = distiller.distill(Memory::MemorySnapshot.new(entries: [existing]), notes)
    assert_equal 1, d.known
    assert(d.drafts.none? { |r| r.assertion == 'Charts need axis labels.' })
    sent = sent_inputs
    assert_equal '- Charts need axis labels', sent['existing_rules']
    assert sent['notes'].start_with?("1. The hero still says lorem ipsum.\n2. Placeholder")
  end

  def test_notes_are_masked_before_either_pass
    secret = 'Ask bob@example.com, key sk-lf-0123456789abcdef0123'
    stub_replies rules_reply([])
    d = distiller.distill(empty, [Note.new(id: 'n1', text: secret, verdict: :negative)])
    sent = sent_inputs['notes']
    assert_equal '1. [negative] Ask [REDACTED:email], key [REDACTED:langfuse]', sent
    assert_equal 'Ask [REDACTED:email], key [REDACTED:langfuse]', d.drafts[0].assertion

    stub_replies rules_reply([])
    raw = distiller(redactor: nil).distill(empty, [Note.new(id: 'n1', text: secret)])
    assert_equal secret, raw.drafts[0].assertion
  end

  def test_feedback_with_a_reason_becomes_a_note
    f = Cosmos::Llm::Observe::Feedback.thumbs('run-7', false, '  wrong file  ')
    note = Note.from_feedback(f)
    assert_equal f.id, note.id
    assert_equal 'wrong file', note.text
    assert_equal :negative, note.verdict
    assert_nil Note.from_feedback(Cosmos::Llm::Observe::Feedback.thumbs('run-8', true))
  end

  def test_proposals_are_written_only_once_approved
    d = D::RuleDistiller.heuristic_only.distill(empty, notes.drop(3))
    p = d.proposals.first
    assert_equal P::Target.memory('rule_charts_need_axis_labels'), p.target
    assert_equal [P::SourceRef.new(kind: :feedback, id: 'n4')], p.provenance

    store = Memory::MarkdownStore.in_memory('memory')
    assert_equal :needs_review, p.decide(P::ReviewPolicy.manual.review(p))
    assert_raises(Cosmos::Llm::Evaluate::ProposalNotApprovedError) { Memory.apply_proposal(store, p) }
    assert_empty store.snapshot.entries

    p.approve
    applied = Memory.apply_proposal(store, p)
    assert applied.written?
    snap = store.snapshot
    e = snap.get('rule_charts_need_axis_labels')
    assert_equal :rule, e.kind
    assert_equal :heuristic, e.source
    assert_includes e.body, 'Source feedback: n4'
    assert snap.index.active?(e.id)
    assert_equal 'Verify future artifacts satisfy: Charts need axis labels.',
                 Memory.rubric_from_snapshot(snap).rules[0].check

    # Unlinked by a person, then applied again: nothing is written, and the
    # entry stays off.
    store.set_active(e.id, false)
    again = Memory.apply_proposal(store, p)
    refute again.written?
    refute store.snapshot.index.active?(e.id)
  end

  def test_the_same_draft_proposes_the_same_id
    a = D::RuleDistiller.heuristic_only.distill(empty, notes.first(1)).proposals.first
    b = D::RuleDistiller.heuristic_only.distill(empty, notes.first(1)).proposals.first
    assert_equal a.id, b.id
  end

  def test_a_rejected_proposal_is_not_written
    p = D::RuleDistiller.heuristic_only.distill(empty, notes.first(1)).proposals.first
    p.decide(P::ReviewPolicy.auto_if_eval_delta(0.02).review_scores(0.8, 0.79))
    store = Memory::MarkdownStore.in_memory('memory')
    assert_raises(Cosmos::Llm::Evaluate::ProposalRejectedError) { Memory.apply_proposal(store, p) }
  end

  def test_a_proposal_for_something_else_is_refused
    p = P::Proposal.new(P::Target.skill('deploy'), P::Patch.replace('x'), 'why')
    p.approve
    assert_raises(Memory::WrongTargetError) { Memory.apply_proposal(Memory::MarkdownStore.in_memory('m'), p) }
    bad = Memory.entry_proposal(Memory::MemoryEntry.create(:rule, 'X', 'y'), 'why')
    bad = P::Proposal.new(bad.target, P::Patch.replace("---\ntype: mood\n---\nbody"), 'why')
    bad.approve
    assert_raises(Memory::UnreadableProposalError) { Memory.apply_proposal(Memory::MarkdownStore.in_memory('m'), bad) }
  end

  def test_the_signature
    sig = D.signature
    assert_equal %i[existing_rules notes], sig.input_fields.keys
    assert_equal %i[rules one_off], sig.output_fields.keys
    assert sig.instructions.start_with?("You turn a user's feedback notes")
  end
end
