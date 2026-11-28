# frozen_string_literal: true

require_relative 'test_helper'
require 'json'

# Proposals, review policies, the eval gate and the book, against the Rust
# crate's golden files (cosmos-llm-rust-evaluate/tests/proposal.rs).
class TestProposal < Minitest::Test
  E = Cosmos::Llm::Evaluate
  P = E::Proposals
  GOLDEN = File.expand_path('../../../rust/cosmos-llm-rust-evaluate/tests/golden', __dir__)

  def golden(name)
    JSON.parse(File.read(File.join(GOLDEN, "#{name}.json"), encoding: Encoding::UTF_8))
  end

  def proposal
    P::Proposal.new(P::Target.memory('deploys'), P::Patch.append('Deploys need a green CI run first.'),
                    'the run waited on CI twice')
               .with_source(P::SourceRef.new(kind: :packet, id: 'pk-1'))
               .with_source(P::SourceRef.new(kind: :run, id: 'run-7'))
               .with_confidence(0.7)
  end

  def demo
    { 'question' => '2+2', 'answer' => '4' }
  end

  def test_applying_the_same_proposal_twice_writes_provenance_once
    p = proposal
    p.approve
    once = p.apply_text("Deploy from main.\n")

    assert_equal "Deploy from main.\nDeploys need a green CI run first.\n\n" \
                 "Source packet: pk-1\nSource run: run-7\nProposal: #{p.id}", once
    assert_predicate p, :applied?
    twice = p.apply_text(once)

    assert_equal once, twice
    assert_equal 1, twice.scan('Source packet: pk-1').length
  end

  def test_a_source_line_already_present_is_not_repeated
    p = proposal
    p.approve

    assert_equal 1, p.apply_text('Source packet: pk-1').scan('Source packet: pk-1').length
  end

  def test_an_unapproved_or_rejected_proposal_is_not_applied
    p = proposal
    assert_raises(E::ProposalNotApprovedError) { p.apply_text('') }
    p.decide(P::ReviewPolicy.manual.review(p))
    assert_raises(E::ProposalNotApprovedError) { p.apply_text('') }
    p.reject('too specific')
    error = assert_raises(E::ProposalRejectedError) { p.apply_text('') }

    assert_equal p.id, error.id
  end

  def test_the_eval_gate_rejects_a_patch_that_scores_lower_and_records_both_scores
    policy = P::ReviewPolicy.auto_if_eval_delta(0.02)
    p = proposal

    assert_equal :reject, p.decide(policy.review_scores(0.80, 0.75))
    assert_equal [0.80, 0.75], [p.review.baseline, p.review.candidate]
    assert_predicate p, :rejected?
    assert_equal 'eval delta -0.0500 < 0.02', p.reason
    # A rise of exactly the threshold applies, despite float error.
    assert_equal :apply, policy.review_scores(0.80, 0.82).decision
    assert_equal :reject, policy.review_scores(0.80, 0.81).decision
    assert_in_delta 0.02, policy.review_scores(0.80, 0.82).delta
  end

  def test_trusted_sources_apply_without_review
    assert_equal :apply, P::ReviewPolicy.auto_if_trusted(['run-7']).review(proposal).decision
    assert_equal :needs_review, P::ReviewPolicy.auto_if_trusted(['run-8']).review(proposal).decision
    assert_equal :needs_review, P::ReviewPolicy.manual.review_scores(0.5, 0.9).decision
  end

  def test_the_gate_runs_the_devset_with_and_without_the_patch
    devset = [%w[2+2 4], %w[3+3 6]].map do |q, a|
      Cosmos::Llm::Predict::Example.new(question: q, answer: a).with_inputs(:question)
    end
    baseline = ->(question:) { Cosmos::Llm::Predict::Prediction.new(answer: question && '4') }
    candidate = ->(question:) { Cosmos::Llm::Predict::Prediction.new(answer: question == '2+2' ? '4' : '6') }
    policy = P::ReviewPolicy.auto_if_eval_delta(0.02)
    metric = E::Metrics.exact_match(:answer)
    review = P.gate(policy, devset, baseline: baseline, candidate: candidate, metric: metric)

    assert_equal [:apply, 0.5, 1.0], [review.decision, review.baseline, review.candidate]
    assert_equal :reject, P.gate(policy, devset, baseline: candidate, candidate: baseline, metric: metric).decision
  end

  def test_demos_are_added_once
    p = P::Proposal.new(P::Target.demos('qa'), P::Patch.demos([demo]), 'a clean example')
    p.approve
    once = p.apply_demos([])

    assert_equal [demo], p.apply_demos(once)
    assert_raises(E::ProposalWrongPatchError) { p.apply_text('') }
    assert_raises(E::ProposalWrongPatchError) { proposal.tap(&:approve).apply_demos([]) }
  end

  def test_the_book_keeps_decisions_and_merges_sources
    book = P::Book.new

    assert book.submit(proposal)
    refute book.submit(proposal.with_source(P::SourceRef.new(kind: :record, id: 'rec-3')))
    id = proposal.id

    assert_equal 3, book[id].provenance.length
    book[id].reject('no')

    refute book.submit(proposal)
    assert_predicate book[id], :rejected?
    assert_empty book.pending
  end

  def test_ids_follow_the_content
    assert_equal proposal.id, proposal.id
    assert_equal 16, proposal.id.length
    refute_equal proposal.id, P::Proposal.new(P::Target.skill('s'), P::Patch.replace('x')).id
    assert_equal 'mine', P::Proposal.new(P::Target.skill('s'), P::Patch.replace('x'), id: 'mine').id
  end

  def golden_book
    book = P::Book.new
    applied = proposal
    applied.approve
    applied.apply_text('Deploy from main.')
    book.submit(applied)
    rejected = P::Proposal.new(P::Target.instructions('summarize'), P::Patch.replace('Summarize in three bullets.'),
                               'shorter summaries scored better in review')
                          .with_source(P::SourceRef.new(kind: :feedback, id: 'run-9/user_rating'))
    rejected.decide(P::ReviewPolicy.auto_if_eval_delta(0.02).review_scores(0.8, 0.75))
    book.submit(rejected)
    book.submit(P::Proposal.new(P::Target.demos('qa'), P::Patch.demos([demo]), 'a clean example'))
    book
  end

  def test_the_book_matches_the_rust_golden
    book = golden_book

    assert_equal golden('proposal_book'), book.to_h
    assert_equal book, P::Book.from_h(golden('proposal_book'))
    assert_equal book, P::Book.from_json(JSON.generate(book))
  end

  def test_review_policies_match_the_rust_golden
    policies = [P::ReviewPolicy.manual, P::ReviewPolicy.auto_if_eval_delta(0.02),
                P::ReviewPolicy.auto_if_trusted(['run-7'])]

    assert_equal golden('review_policies'), policies.map(&:to_h)
    assert_equal(policies, golden('review_policies').map { |h| P::ReviewPolicy.from_h(h) })
  end

  def test_a_proposal_can_cite_a_crystallized_run
    packet = Cosmos::Llm::Observe::SourcePacket.from_messages('run-1', [[:assistant, 'Deployed after CI.']])
    p = proposal.with_source(P::SourceRef.new(kind: :packet, id: packet.id))
    p.decide(P::ReviewPolicy.auto_if_trusted([packet.id]).review(p))

    assert_includes p.apply_text(''), "Source packet: #{packet.id}"
  end
end
