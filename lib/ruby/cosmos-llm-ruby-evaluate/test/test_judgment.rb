# frozen_string_literal: true

require_relative 'test_helper'
require 'json'

# The Judgment IR shares its shape with the Rust panel::Judgment.
class TestJudgment < Minitest::Test
  Judgment = Cosmos::Llm::Evaluate::Judgment
  Verdict = Cosmos::Llm::Evaluate::Verdict
  RUST_GOLDEN = File.expand_path('../../../rust/cosmos-llm-rust-evaluate/tests/golden/critique_report.json', __dir__)

  def test_rust_judgments_round_trip
    rounds = JSON.parse(File.read(RUST_GOLDEN))['rounds']
    rounds.flat_map { |r| r['judgments'] }.each do |hash|
      assert_equal hash, Judgment.from_h(hash).to_h
    end
  end

  def test_empty_fields_are_left_out
    judgment = Judgment.new(role: 'judge', verdicts: [Verdict.new(criterion: 'a', verdict: 'PASS')])

    assert_equal({ 'role' => 'judge', 'verdicts' => [{ 'criterion' => 'a', 'verdict' => 'passed' }] }, judgment.to_h)
    assert_equal judgment, Judgment.from_h(JSON.parse(JSON.generate(judgment)))
  end

  def test_from_values_reads_judge_output_like_the_rust_lowering
    judgment = Judgment.from_values('a11y', 'score' => '7.5', 'must_fix' => ['Fix contrast', ' '], 'notes' => 'ok',
                                            'dims' => { 'contrast' => 6 })

    assert_in_delta 7.5, judgment.score
    assert_equal ['Fix contrast'], judgment.must_fix
    assert_equal({ 'contrast' => 6.0 }, judgment.dims)
    assert_raises(Cosmos::Llm::Evaluate::JudgeError) { Judgment.from_values('x', 'score' => 'high') }
    assert_raises(Cosmos::Llm::Evaluate::JudgeError) { Judgment.from_values('x', 'must_fix' => [1]) }
  end

  def test_passed_needs_every_criterion_assessed_and_passed
    verdicts = [Verdict.new(criterion: 'a', verdict: 'passed'), Verdict.new(criterion: 'b', verdict: 'unassessed')]

    refute_predicate Judgment.new(role: 'j', verdicts: verdicts), :passed?
    assert_predicate Judgment.new(role: 'j', verdicts: verdicts.first(1)), :passed?
  end
end
