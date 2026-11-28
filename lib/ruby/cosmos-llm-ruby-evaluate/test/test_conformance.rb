# frozen_string_literal: true

require_relative 'test_helper'
require 'json'

# Conformance classification, reports, and the rollout ratchet, against the
# Rust crate's golden files (tests/conformance.rs).
class TestConformance < Minitest::Test
  C = Cosmos::Llm::Evaluate::Conformance
  R = Cosmos::Llm::Evaluate::Ratchet
  GOLDEN = File.expand_path('../../../rust/cosmos-llm-rust-evaluate/tests/golden', __dir__)

  def golden(name)
    JSON.parse(File.read(File.join(GOLDEN, "#{name}.json"), encoding: Encoding::UTF_8))
  end

  def test_the_observation_matches_the_rust_golden
    seen = C::Observation.incomplete(['copy']).with_warning('unknown tag <NOTE> at byte 120')

    assert_equal golden('conformance_observation'), seen.to_h
    assert_equal seen, C::Observation.from_h(golden('conformance_observation'))
  end

  def sample_report
    rows = [C::Observation.complete,
            C::Observation.complete.with_warning('unknown tag <NOTE> skipped at byte 120'),
            C::Observation.incomplete(['copy']),
            C::Observation.errored('model call failed: timeout'),
            C::Observation.complete].each_with_index.map { |seen, i| C::Row.from_observation(i, seen) }
    C::Report.new(model: 'mock-model', module_name: 'critique', rows: rows.reverse)
  end

  def test_the_report_matches_the_rust_golden
    report = sample_report

    assert_equal golden('conformance_report'), report.to_h
    assert_equal report, C::Report.from_h(golden('conformance_report'))
    assert_equal 'mock-model on critique: 40.0% shipped, 80.0% clean (2/5 shipped, 2 degraded, 1 failed)',
                 report.summary
    assert_equal 1, report.first_protocol_problem.index
  end

  def test_one_warning_after_a_clean_result_is_degraded_not_shipped
    outcome = C.classify(C::Observation.complete.with_warning('duplicate <SHIP> skipped at byte 912'))

    assert_equal C::Outcome.degraded(:warning, 'duplicate <SHIP> skipped at byte 912'), outcome
    assert C.classify(C::Observation.complete).shipped?
  end

  def test_the_rules_run_in_order
    assert_equal :parse_error, C.classify(C::Observation.new(parse_error: 'bad', error: 'also')).reason
    assert_equal C::Outcome.failed(:error, 'boom'), C.classify(C::Observation.errored('boom').with_warning('w'))
    two = C::Observation.incomplete(['x']).with_warning('a').with_warning('b')

    assert_equal 'a (and 1 more)', C.classify(two).detail
    assert_equal C::Outcome.degraded(:incomplete_result, 'missing: a, b'),
                 C.classify(C::Observation.incomplete(%w[a b]))
    assert_equal C::Outcome.failed(:no_result), C.classify(C::Observation.new)
    refute_predicate C::Outcome.failed(:error), :protocol_problem?
    assert_predicate C::Outcome.failed(:no_result), :protocol_problem?
  end

  def test_an_empty_report_has_zero_rates
    report = C::Report.new(model: 'm', module_name: 'x', rows: [])

    assert_in_delta 0.0, report.shipped_rate
    assert_nil report.first_protocol_problem
  end

  # Ratchet

  def days(from, count)
    start = Date.parse(from)
    Array.new(count) { |i| (start + i).strftime('%Y-%m-%d') }
  end

  def passing(dates)
    dates.map { |d| R::DailyStat.new(date: d, runs: 20, shipped: 19, clean: 20) }
  end

  def test_the_policy_and_stats_match_the_rust_goldens
    assert_equal golden('ratchet_policy'), R::Policy.new.to_h
    assert_equal R::Policy.new, R::Policy.from_h(golden('ratchet_policy'))
    assert_equal R::Policy.new(window_days: 3), R::Policy.from_h('window_days' => 3)
    stats = [R::DailyStat.new(date: '2026-11-26', runs: 20, shipped: 19, clean: 20),
             R::DailyStat.new(date: '2026-11-27', runs: 20, shipped: 17, clean: 19)]

    assert_equal golden('ratchet_stats'), stats.map(&:to_h)
    assert_equal(stats, golden('ratchet_stats').map { |h| R::DailyStat.from_h(h) })
  end

  def test_the_decisions_match_the_rust_golden
    decisions = [R.evaluate(passing(days('2026-11-14', 14)), R::Policy.new, '2026-11-27'),
                 R.evaluate(golden('ratchet_stats'), R::Policy.new(window_days: 3), '2026-11-27'),
                 R.evaluate([R::DailyStat.new(date: '2026-11-20', runs: 10, shipped: 4, clean: 10)],
                            R::Policy.new, '2026-11-27')]

    assert_equal golden('ratchet_decisions'), decisions.map(&:to_h)
    assert_equal(decisions, golden('ratchet_decisions').map { |h| R::Decision.from_h(h) })
  end

  def test_thirteen_passing_days_and_one_missing_day_hold_naming_it
    dates = days('2026-11-14', 14)
    decision = R.evaluate(passing(dates - ['2026-11-20']), R::Policy.new, '2026-11-27')

    assert_predicate decision, :hold?
    assert_equal R::HoldReason.new(kind: :missing_days, detail: ['2026-11-20']), decision.reason
    assert_equal [13, 13], [decision.passing_days, decision.observed_days]
    assert_equal 'no data for 2026-11-20', decision.reason.to_s
  end

  def test_one_day_at_0_40_demotes_and_one_at_0_50_holds
    dates = days('2026-11-14', 14)
    stats = passing(dates[1..])
    low = ->(shipped) { R::DailyStat.new(date: dates[0], runs: 100, shipped: shipped, clean: 100) }
    demoted = R.evaluate([low.call(40), *stats], R::Policy.new, '2026-11-27')

    assert_equal R::Decision.demote('2026-11-14', 0.4, 0.45), demoted
    held = R.evaluate([low.call(50), *stats], R::Policy.new, '2026-11-27')

    assert_equal R::HoldReason.new(kind: :below_threshold, detail: ['2026-11-14']), held.reason
    assert_equal 13, held.passing_days
  end

  def test_days_are_run_weighted_and_rows_outside_the_window_are_ignored
    policy = R::Policy.new(window_days: 1)
    stats = [R::DailyStat.new(date: '2026-11-27', runs: 10, shipped: 10, clean: 10),
             R::DailyStat.new(date: '2026-11-27', runs: 30, shipped: 26, clean: 30),
             R::DailyStat.new(date: '2026-11-01', runs: 10, shipped: 0, clean: 0)]

    assert_equal R::Decision.promote(1), R.evaluate(stats, policy, '2026-11-27')
  end

  def test_bad_input_holds_with_a_reason
    assert_equal :invalid_policy, R.evaluate([], R::Policy.new(window_days: 0), '2026-11-27').reason.kind
    assert_equal :invalid_policy, R.evaluate([], R::Policy.new(shipped_threshold: 1.5), '2026-11-27').reason.kind
    assert_equal R::HoldReason.new(kind: :invalid_today, detail: '2026-02-29'),
                 R.evaluate([], R::Policy.new, '2026-02-29').reason
    bad = R.evaluate([R::DailyStat.new(date: '2026-11-27', runs: 0, shipped: 0, clean: 0)],
                     R::Policy.new(window_days: 1), '2026-11-27')

    assert_equal R::HoldReason.new(kind: :invalid_stats, detail: ['2026-11-27 has no runs']), bad.reason
  end

  def test_a_demote_is_not_hidden_by_a_gap
    stats = [R::DailyStat.new(date: '2026-11-27', runs: 10, shipped: 1, clean: 10)]

    assert_predicate R.evaluate(stats, R::Policy.new, '2026-11-27'), :demote?
  end

  def test_daily_stats_come_from_reports
    assert_equal R::DailyStat.new(date: '2026-11-27', runs: 5, shipped: 2, clean: 4),
                 R::DailyStat.from_report('2026-11-27', sample_report)
  end
end
