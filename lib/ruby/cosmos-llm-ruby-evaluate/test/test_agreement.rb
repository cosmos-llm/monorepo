# frozen_string_literal: true

require_relative 'test_helper'

# Judge agreement with human labels.
class TestAgreement < Minitest::Test
  Agreement = Cosmos::Llm::Evaluate::Agreement
  Evaluate = Cosmos::Llm::Evaluate

  def test_kappa_matches_a_worked_example
    # 50 items: both yes 20, judge yes/human no 5, judge no/human yes 10, both no 15.
    judge = (%w[y] * 20) + (%w[y] * 5) + (%w[n] * 10) + (%w[n] * 15)
    human = (%w[y] * 20) + (%w[n] * 5) + (%w[y] * 10) + (%w[n] * 15)

    report = Agreement.measure(judge, human)

    assert_in_delta 0.7, report.agreement
    assert_in_delta 0.4, report.kappa, 1e-9
    assert_equal 50, report.n
    assert_equal 5, report.confusion[%w[y n]]
  end

  def test_a_judge_that_always_passes_has_no_kappa_on_a_skewed_sample
    report = Agreement.measure(%w[passed] * 10, (%w[passed] * 9) + %w[failed])

    assert_in_delta 0.9, report.agreement
    assert_in_delta 0.0, report.kappa
  end

  def test_nil_labels_are_skipped_and_lengths_must_match
    report = Agreement.measure(['passed', nil, 'failed'], %w[passed passed failed])

    assert_equal 2, report.n
    assert_equal 1, report.skipped
    assert_in_delta 1.0, report.kappa
    assert_raises(Evaluate::ConfigurationError) { Agreement.measure(%w[a], %w[a b]) }
  end

  def test_labels_read_judgments_off_a_result
    verdict = ->(v) { Evaluate::Verdict.new(criterion: 'correct', verdict: v) }
    rows = [
      Evaluate::Result::Row.new(score: 1.0,
                                detail: Evaluate::Judgment.new(role: 'j',
                                                               verdicts: [verdict.call('passed')])),
      Evaluate::Result::Row.new(score: 0.0,
                                detail: Evaluate::Judgment.new(role: 'j',
                                                               verdicts: [verdict.call('unassessed')])),
      Evaluate::Result::Row.new(score: 0.0, detail: Evaluate::Judgment.skipped('j', 'truncated'),
                                error: RuntimeError.new)
    ]
    result = Evaluate::Result.new(rows)

    assert_equal ['passed', nil, nil], Agreement.labels(result, criterion: :correct)
    assert_equal ['passed', 'failed', nil], Agreement.labels(result)
  end
end
