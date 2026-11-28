# frozen_string_literal: true

require_relative 'test_helper'
require 'json'

# The judge panel: composite, decisions, fallback, weak debate, and the Rust
# crate's golden files.
class TestPanel < Minitest::Test
  E = Cosmos::Llm::Evaluate
  Panel = E::Panel
  JudgeSpec = E::JudgeSpec
  Judgment = E::Judgment
  PanelWarning = E::PanelWarning
  GOLDEN = File.expand_path('../../../rust/cosmos-llm-rust-evaluate/tests/golden', __dir__)

  def golden(name)
    JSON.parse(File.read(File.join(GOLDEN, "#{name}.json"), encoding: Encoding::UTF_8))
  end

  def j(role, score = nil, **fields)
    Judgment.new(role: role, score: score, **fields)
  end

  # open-design's panel: the author is heard at weight 0 (tests/panel.rs).
  def theater(**options)
    Panel.new(judges: [JudgeSpec.new(role: 'designer', weight: 0.0),
                       JudgeSpec.new(role: 'critic', weight: 0.4, dimensions: %w[hierarchy contrast],
                                     rubric: 'Is the layout clear and legible?'),
                       JudgeSpec.new(role: 'brand', weight: 0.2), JudgeSpec.new(role: 'a11y', weight: 0.2),
                       JudgeSpec.new(role: 'copy', weight: 0.2)], **options)
  end

  def round_of(panel, number, scores)
    panel.close_round(number, scores.map { |role, score| j(role, score) })
  end

  def sample_report
    panel = theater(max_rounds: 2)
    first = panel.close_round(1, [
                                j('designer', notes: 'Bold grid, one accent CTA.'),
                                j('critic', 6.4, dims: { 'hierarchy' => 6.0, 'contrast' => 7.0 },
                                                 must_fix: ['Darken the CTA to 4.5:1.', 'Use an 8px rhythm.']),
                                j('a11y', 7.0, must_fix: ['darken the  CTA to 4.5:1.']),
                                j('copy', 8.0)
                              ])
    second = panel.close_round(2, [j('critic', 8.6), j('brand', 8.0), j('a11y', 9.0), j('copy', 8.5)])
    panel.conclude([first, second])
  end

  def test_the_panel_matches_the_rust_golden
    json = golden('panel')

    assert_equal json, theater.to_h
    assert_equal theater, Panel.from_h(json)
    assert_equal json, JSON.parse(JSON.generate(theater))
  end

  def test_the_critique_report_matches_the_rust_golden
    json = golden('critique_report')

    assert_equal json, sample_report.to_h
    assert_equal sample_report, E::CritiqueReport.from_h(json)
    assert_equal json, JSON.parse(JSON.generate(E::CritiqueReport.from_h(json)))
  end

  def test_the_sample_run_converges_in_round_two
    report = sample_report
    first = report.rounds[0]

    assert_equal 'converged', report.status.type
    assert_equal 2, report.chosen
    # (6.4*0.4 + 7*0.2 + 8*0.2) / 0.8, brand missing.
    assert_in_delta 6.95, first.composite
    assert_equal 2, first.must_fix_count, 'a repeated blocker counts once'
    assert_equal 'revise', first.decision
    assert_equal 'ship', report.rounds[1].decision
  end

  def test_a_judge_returning_nothing_is_excluded_and_the_rest_sum_to_one
    panel = theater
    judgments = [j('designer', 10.0), j('critic', 8.0), j('brand'), j('a11y', 6.0), j('copy', Float::NAN)]
    weights = panel.effective_weights(judgments)

    assert_equal %w[critic a11y], weights.map(&:first)
    assert_in_delta 1.0, weights.sum { |_, w| w }, 1e-12
    # (8*0.4 + 6*0.2) / 0.6; the weight-0 designer's 10 does not count.
    assert_in_delta 7.3333, panel.composite(judgments), 1e-12

    nobody = round_of(panel, 1, [['designer', 9.0], ['critic', nil]])
    assert_nil nobody.composite
    assert_equal 'revise', nobody.decision, 'no verdict cannot ship'
  end

  def test_a_skipped_judge_from_the_llm_judge_has_no_score
    skipped = Judgment.skipped('copy', 'truncated', detail: 'cut off')
    round = theater.close_round(1, [j('critic', 9.0), skipped])

    assert_in_delta 9.0, round.composite
    assert_equal 'ship', round.decision
  end

  def test_composite_8_5_with_one_must_fix_revises
    panel = Panel.new(judges: [JudgeSpec.new(role: 'critic', weight: 1.0)])

    round = panel.close_round(1, [j('critic', 8.5, must_fix: ['Cite the source.'])])
    assert_in_delta 8.5, round.composite
    assert_equal 'revise', round.decision
    assert_equal 'ship', panel.close_round(1, [j('critic', 8.5)]).decision
    assert_equal 'stop', panel.close_round(3, [j('critic', 8.5, must_fix: ['x'])]).decision

    seated = Panel.new(judges: [JudgeSpec.new(role: 'author', weight: 0), JudgeSpec.new(role: 'critic', weight: 1)])
    round = seated.close_round(1, [j('author', must_fix: ['Hero image is missing.']), j('critic', 9.0)])
    assert_equal 'revise', round.decision, 'a blocker from a weight-0 seat still blocks'
  end

  def test_ship_best_returns_the_highest_round_preferring_the_later_on_a_tie
    panel = theater
    rounds = [round_of(panel, 1, [['critic', 7.0]]), round_of(panel, 2, [['critic', 7.5]]),
              round_of(panel, 3, [['critic', 7.5]])]
    assert_equal 'stop', rounds[2].decision

    report = panel.conclude(rounds)
    assert_equal({ 'type' => 'fallback', 'kind' => 'ship_best' }, report.status.to_h)
    assert_equal 3, report.chosen

    rounds = [round_of(panel, 1, [['critic', 7.0]]), round_of(panel, 2, [['critic', 7.9]]),
              round_of(panel, 3, [['critic', nil]])]
    assert_equal 2, panel.select_fallback(rounds), 'unscored ranks last'
    assert_equal 3, panel.with(fallback: 'ship_last').select_fallback(rounds)

    report = panel.with(fallback: 'fail').conclude(rounds, stopped: 'author failed')
    assert_equal 'failed', report.status.type
    assert_nil report.chosen
    assert_nil report.composite
    assert_equal 'author failed', report.to_h['stopped']
  end

  def test_a_judge_copying_another_judges_must_fix_raises_weak_debate
    panel = theater
    round = panel.close_round(1, [
                                j('critic', 6.0, must_fix: ['Raise contrast on the CTA.', 'Shorten the headline.']),
                                j('brand', 6.0, must_fix: ['  raise CONTRAST on the   cta. ']),
                                j('copy', 6.0, must_fix: ['Shorten the headline.', 'Drop the second CTA.'])
                              ])
    assert_equal [PanelWarning.weak_debate('brand', 'critic')], round.warnings

    twins = panel.close_round(1, [j('critic', 6.0, must_fix: ['Same thing.']),
                                  j('a11y', 6.0, must_fix: ['same thing.'])])
    assert_equal [PanelWarning.weak_debate('a11y', 'critic')], twins.warnings,
                 'identical lists warn once, against the earlier judge'
  end

  def test_unknown_duplicate_and_out_of_range_judgments
    round = theater.close_round(1, [j('intern', 9.0), j('critic', 14.0), j('critic', 1.0)])

    assert_equal [PanelWarning.unknown_role('intern'), PanelWarning.score_clamped('critic', 14.0),
                  PanelWarning.duplicate_role('critic')], round.warnings
    assert_in_delta 10.0, round.composite
    assert_equal({ 'type' => 'score_clamped', 'role' => 'critic', 'given' => 14.0 }, round.warnings[1].to_h)
  end

  def test_claimed_composites_are_rechecked
    panel = theater
    round = round_of(panel, 1, [['critic', 8.0], ['copy', 7.0]])

    assert_in_delta 7.6667, round.composite, 1e-12
    assert_nil panel.check_claim(round, 7.67)
    assert_equal PanelWarning.composite_mismatch(1, 8.6, 7.6667), panel.check_claim(round, 8.6)
  end

  def test_invalid_panels_are_rejected
    assert theater.validate!
    bad = [
      Panel.new(judges: []),
      Panel.new(judges: [JudgeSpec.new(role: 'a', weight: 0)]),
      Panel.new(judges: [JudgeSpec.new(role: 'a', weight: 1), JudgeSpec.new(role: 'a', weight: 1)]),
      Panel.new(judges: [JudgeSpec.new(role: 'a', weight: -1), JudgeSpec.new(role: 'b', weight: 1)]),
      theater(threshold: 11.0), theater(max_rounds: 0), theater(scale: 0.0), theater(fallback: 'shrug'),
      theater(v: 2)
    ]
    bad.each { |panel| assert_raises(E::ConfigurationError, panel.inspect) { panel.validate! } }
  end

  def test_the_revision_message_lists_blockers_then_notes
    panel = theater
    round = sample_report.rounds[0]
    message = panel.revision_message(round)

    assert message.start_with?("<critique round=\"1\">\nRound 1 scored 6.95 against a threshold of 8 (scale 10), " \
                               'with 2 blocking item(s).')
    assert_includes message, "Must fix:\n- [critic] Darken the CTA to 4.5:1.\n- [critic] Use an 8px rhythm.\n" \
                             '- [a11y] darken the  CTA to 4.5:1.'
    assert_includes message, "Notes:\n- [designer] Bold grid, one accent CTA."
    assert message.end_with?("reply with the revised draft only.\n</critique>")
  end

  def test_critique_metrics_read_a_recorded_run
    example = Cosmos::Llm::Predict::Example.new
    prediction = ->(value) { Cosmos::Llm::Predict::Prediction.new(critique: value) }
    report = sample_report

    assert_in_delta 0.854, E::Metrics.critique_composite.call(example, prediction.call(report))
    assert_in_delta 0.854, E::Metrics.critique_composite.call(example, prediction.call(report.to_h))
    assert_in_delta 1.0, E::Metrics.critique_no_blockers.call(example, prediction.call(report))

    failed = theater(fallback: 'fail').conclude([round_of(theater, 1, [['critic', 7.0]])])
    assert_in_delta 0.0, E::Metrics.critique_composite.call(example, prediction.call(failed))
    assert_in_delta 0.0, E::Metrics.critique_no_blockers.call(example, prediction.call(failed))
    assert_in_delta 0.0, E::Metrics.critique_composite.call(example, Cosmos::Llm::Predict::Prediction.new)
    assert_raises(E::MetricError) { E::Metrics.critique_composite.call(example, prediction.call('nope')) }
  end
end
