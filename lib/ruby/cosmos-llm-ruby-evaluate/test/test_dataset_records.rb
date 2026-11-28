# frozen_string_literal: true

require_relative 'test_helper'
require 'json'

# Devsets from eval records (cosmos-llm-rust-evaluate/tests/dataset.rs).
class TestDatasetRecords < Minitest::Test
  E = Cosmos::Llm::Evaluate
  O = Cosmos::Llm::Observe
  GOLDEN = File.expand_path('../../../rust/cosmos-llm-rust-evaluate/tests/golden', __dir__)

  def run_record(id)
    O::EvalRecord.builder(id).input('question', '2+2?').output('answer', '4').prompt_digest('d').model('m')
                 .outcome(:success).traced
  end

  def test_a_run_without_a_prompt_digest_is_excluded_under_require_complete
    no_digest = O::EvalRecord.builder('b').model('m').outcome(:success).traced.build
    built = E::Dataset.from_records([run_record('a').build, no_digest]).build

    assert_equal ['a'], built.included
    assert_equal [E::Exclusion.new(run_id: 'b', reason: { 'type' => 'incomplete',
                                                          'reasons' => ['prompt_identity_missing'] })],
                 built.excluded
    loose = E::Dataset.from_records([run_record('a').build, no_digest]).require_complete(false).build

    assert_equal %w[a b], loose.included
  end

  def test_records_become_examples_with_inputs_and_labels
    store = O::ObjectStore.memory
    record = run_record('a').freeze_bytes('notes', store, 'mail bob@example.com', 'text/plain').build
    example = E::Dataset.from_records([record]).build.examples.first

    assert_equal '2+2?', example.inputs[:question]
    assert_equal 'object', example.inputs[:notes]['type']
    assert_equal record.inputs['notes'].object.sha256, example.inputs[:notes]['sha256']
    assert_equal({ answer: '4' }, example.labels)
  end

  def test_a_private_record_is_not_included_without_promote
    record = run_record('c').sensitivity(:private).build

    built = E::Dataset.from_records([record]).build

    assert_empty built.examples
    assert_equal E::ExclusionReason.new(type: :needs_promotion, sensitivity: :private), built.excluded.first.reason
    assert_equal ['c'], E::Dataset.from_records([record]).promote(record).build.included
  end

  def test_records_that_disagree_about_a_run_collide
    records = [run_record('a').build, run_record('a').build, run_record('b').build,
               run_record('b').output('answer', '5').build]
    built = E::Dataset.from_records(records).build

    assert_equal ['a'], built.included
    assert_equal 2, built.excluded.length
    assert(built.excluded.all? { |e| e.reason.reasons == [:cross_ledger_collision] })
    assert_equal %w[a b], E::Dataset.from_records(records).require_complete(false).build.included
  end

  def test_the_filter_runs_first
    records = [run_record('a').build, run_record('b').outcome(:failed).build]
    built = E::Dataset.from_records(records).filter(&:success?).build

    assert_equal ['a'], built.included
    assert_equal :filtered, built.excluded.first.reason.type
  end

  def test_records_read_from_hashes_and_the_devset_runs
    hash = run_record('a').build.to_h
    built = E::Dataset.from_records([hash]).build
    program = ->(question:) { Cosmos::Llm::Predict::Prediction.new(answer: question == '2+2?' ? '4' : '') }

    assert_in_delta 1.0, E.run(program, built, metric: E::Metrics.exact_match(:answer)).score
  end

  def test_exclusions_match_the_rust_golden
    json = JSON.parse(File.read(File.join(GOLDEN, 'dataset_exclusions.json')))
    exclusions = [E::Exclusion.new(run_id: 'a', reason: E::ExclusionReason.new(type: :filtered)),
                  E::Exclusion.new(run_id: 'b', reason: E::ExclusionReason.new(
                    type: :incomplete, reasons: %i[prompt_identity_missing cross_ledger_collision]
                  )),
                  E::Exclusion.new(run_id: 'c', reason: E::ExclusionReason.new(type: :needs_promotion,
                                                                               sensitivity: :private))]

    assert_equal json, exclusions.map(&:to_h)
    assert_equal(exclusions, json.map { |h| E::Exclusion.from_h(h) })
  end
end
