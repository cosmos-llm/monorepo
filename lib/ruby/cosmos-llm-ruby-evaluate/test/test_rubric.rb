# frozen_string_literal: true

require_relative 'test_helper'
require 'json'

# Rule self-check: rubric prompt and schema, scorecard splitting, coverage,
# the metric, and the Rust crate's golden files.
class TestRubric < Minitest::Test
  E = Cosmos::Llm::Evaluate
  Rubric = E::Rubric
  RubricRule = E::RubricRule
  Scorecard = E::Scorecard
  ScorecardRow = E::ScorecardRow
  Check = E::RubricCoverage
  GOLDEN = File.expand_path('../../../rust/cosmos-llm-rust-evaluate/tests/golden', __dir__)

  def golden(name)
    JSON.parse(File.read(File.join(GOLDEN, "#{name}.json"), encoding: Encoding::UTF_8))
  end

  # The rubric of tests/rubric.rs.
  def rubric
    Rubric.new(rules: [
                 RubricRule.new(id: 'no-filler', assertion: 'No placeholder copy',
                                check: 'No lorem ipsum or sample content anywhere on the page.'),
                 RubricRule.new(id: 'contrast', assertion: 'Body text meets contrast requirements',
                                check: 'Body text contrast ratio is at least 4.5:1.'),
                 RubricRule.new(id: 'cite-numbers', assertion: 'Every statistic cites its source')
               ])
  end

  def row(rule, status, note = '')
    ScorecardRow.new(rule: rule, status: status, note: note)
  end

  def card(*rows)
    Scorecard.new(rows: rows)
  end

  def sample_card
    Scorecard.new(status: 'partial', summary: '2/3 passed, 1 fixed',
                  rows: [row('no-filler', 'pass'), row('contrast', 'fixed', 'Darkened body text to #333.'),
                         row('Each statistic now links its source', 'fail', 'The uptime figure has no source yet.')])
  end

  def test_goldens_round_trip
    { 'rubric' => [rubric, Rubric], 'scorecard' => [sample_card, Scorecard],
      'rubric_coverage' => [Check.check(rubric, sample_card), E::Coverage] }.each do |name, (value, klass)|
      json = golden(name)
      assert_equal json, value.to_h, name
      assert_equal value, klass.from_h(json), name
      assert_equal json, JSON.parse(JSON.generate(klass.from_h(json))), name
    end
  end

  def test_a_scorecard_missing_one_rule_fails_with_it_uncovered
    coverage = Check.check(rubric, card(row('no-filler', 'pass'), row('contrast', 'fixed', 'Darkened the gray.')))

    assert_equal 'fail', coverage.status
    assert_equal ['cite-numbers'], coverage.uncovered
    assert_equal 2, coverage.covered
    assert_empty coverage.failed
    assert_equal ['contrast'], coverage.fixed
    assert_in_delta 2.0 / 3, coverage.adherence
  end

  def test_a_paraphrase_sharing_two_significant_words_covers_the_rule
    rule = rubric.rules[2]
    # "statistic" and "source" are shared; "every" is a stopword.
    assert Check.covers?('Each statistic now links its source', rule)
    refute Check.covers?('Added a statistic', rule), 'one shared word is not enough'

    coverage = Check.check(rubric, card(row('No placeholder copy', 'pass'),
                                        row('body text contrast ratio is at least 4.5:1', 'pass'),
                                        row('Each statistic now links its source', 'pass')))
    assert_equal 'pass', coverage.status
    assert_in_delta 1.0, coverage.adherence
  end

  def test_matching_follows_the_length_floors
    short = RubricRule.new(id: 'r1', assertion: 'Tabs', check: 'Indent')
    refute Check.covers?('tabs', short), 'assertion under 5 characters and check under 8'
    assert Check.covers?('R1', short), 'the id matches regardless of case'

    rule = RubricRule.new(id: 'r2', assertion: 'Use tabs', check: 'Indentation uses tabs')
    assert Check.covers?('use tabs everywhere', rule)
    assert Check.covers?('tabs', rule), 'row inside the assertion'
    refute Check.covers?('   ', rule)
    assert_equal %w[每日检查报告], Check.significant_words('每日检查报告 ok!')
  end

  def test_no_scorecard_is_missing_and_an_empty_rubric_is_skipped
    missing = Check.check(rubric, nil)
    assert_equal 'missing', missing.status
    assert_equal 3, missing.uncovered.length
    assert_in_delta 0.0, missing.adherence

    skipped = Check.check(Rubric.new, nil)
    assert_equal 'skipped', skipped.status
    assert_equal 'no_rules', skipped.skip_reason
    assert_equal 'no_output', Check.check_output(rubric, nil).skip_reason
    assert_equal 'missing', Check.check_output(rubric, 'No card here.').status
  end

  def test_any_failed_row_fails_even_when_every_rule_is_covered
    coverage = Check.check(rubric, card(row('no-filler', 'pass'), row('contrast', 'fail', 'Needs a brand decision.'),
                                        row('cite-numbers', 'pass'), row('something unrelated', 'fail')))

    assert_equal 'fail', coverage.status
    assert_empty coverage.uncovered
    assert_equal ['contrast'], coverage.failed
    assert_equal 2, coverage.failed_rows
  end

  def test_the_claimed_status_is_reported_not_trusted
    coverage = Check.check(rubric, Scorecard.new(status: 'pass', rows: [row('no-filler', 'pass')]))

    assert_equal 'pass', coverage.claimed
    assert_equal 'fail', coverage.status
  end

  def test_split_keeps_malformed_and_unclosed_cards_as_text
    text = "Intro.\n<SCORECARD>```json\n{\"rows\": [{\"rule\": \"x\", \"status\": \"pass\"}]}\n```</Scorecard>\n" \
           '<scorecard>{not json}</scorecard> mid <scorecards>no</scorecards> <scorecard>{"rows": []}'
    segments = Check.split(text)

    assert_equal 3, segments.length
    assert_equal "Intro.\n", segments[0].text
    assert segments[1].card?
    assert_equal 'x', segments[1].card.rows[0].rule
    assert segments[1].text.start_with?('<SCORECARD>') && segments[1].text.end_with?('</Scorecard>')
    assert_includes segments[2].text, '{not json}'
    assert segments[2].text.end_with?('{"rows": []}')
    assert_equal text, segments.map(&:text).join
    assert_equal 'card', segments[1].to_h['type']
  end

  def test_the_first_card_wins_and_bad_cards_are_text
    text = '<scorecard>{"summary": "first"}</scorecard><scorecard>{"summary": "second"}</scorecard>'
    assert_equal 'first', Check.find_scorecard(text).summary
    assert_nil Check.find_scorecard('<scorecard>[1, 2]</scorecard>')
    assert_nil Check.find_scorecard('<scorecard>{"rows": [{"rule": "x", "status": "maybe"}]}</scorecard>')
    assert_nil Check.find_scorecard('<scorecard>{"rows": [{"status": "pass"}]}</scorecard>')
  end

  def test_the_prompt_lists_every_rule_and_the_schema_limits_ids
    text = rubric.prompt_text

    assert_includes text, "- `no-filler`: No placeholder copy\n  Check: No lorem ipsum"
    assert_includes text, "- `cite-numbers`: Every statistic cites its source\n\n<scorecard>"
    assert text.rstrip.end_with?('do not add rules of your own.')
    assert_equal '', Rubric.new.prompt_text
    assert_equal %w[no-filler contrast cite-numbers],
                 rubric.scorecard_schema.dig('properties', 'rows', 'items', 'properties', 'rule', 'enum')
  end

  def test_the_metric_reads_text_or_a_card_and_can_gate
    reply = <<~TEXT
      Page.
      <scorecard>{"status": "pass", "rows": [
        {"rule": "no-filler", "status": "pass"},
        {"rule": "contrast", "status": "fail"},
        {"rule": "cite-numbers", "status": "pass"}]}</scorecard>
    TEXT
    prediction = Cosmos::Llm::Predict::Prediction.new(reply: reply)
    soft = E::Metrics.rubric_adherence(:reply, rubric: rubric)

    assert_in_delta 2.0 / 3, soft.call(nil, prediction)
    assert_in_delta 0.0, E::Metrics.rubric_adherence(:reply, rubric: rubric, gate: true).call(nil, prediction)

    rows = [{ 'rule' => 'no-filler', 'status' => 'pass' }, { 'rule' => 'contrast', 'status' => 'fixed' },
            { 'rule' => 'cite-numbers', 'status' => 'pass' }]
    gate = E::Metrics.rubric_adherence(:card, rules: rubric.rules.map(&:to_h), gate: true)
    assert_in_delta 1.0, gate.call(nil, Cosmos::Llm::Predict::Prediction.new(card: { 'rows' => rows }))
    assert_in_delta 0.0, soft.call(nil, Cosmos::Llm::Predict::Prediction.new)
    assert_raises(E::MetricError) { soft.call(nil, Cosmos::Llm::Predict::Prediction.new(reply: 7)) }
    assert_raises(E::ConfigurationError) { E::Metrics.rubric_adherence(:reply) }
  end
end
