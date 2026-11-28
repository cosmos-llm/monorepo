# frozen_string_literal: true

require_relative 'test_helper'
require 'tmpdir'

# Object refs, eval records and the event recorder, against the Rust crate's
# golden files (tests/golden.rs, tests/records.rs).
class TestRecords < Minitest::Test
  O = Cosmos::Llm::Observe

  def golden(name) = RustCrate.json("tests/golden/#{name}.json")

  def sample_record
    store = O::ObjectStore.memory
    O::EvalRecord.builder('run-1')
                 .input('question', 'Summarize the notes for bob@example.com')
                 .freeze_bytes('notes', store, "# Notes\nShip on Friday.\n", 'text/markdown')
                 .input_missing('attachment', 'could not read /home/eve/report.pdf')
                 .output('answer', 'Ship on Friday.')
                 .prompt_digest('3f2a9c0d1e2b4a5f')
                 .model('claude-sonnet-4-5')
                 .usage(O::RecordUsage.new(prompt_tokens: 1200, completion_tokens: 80, cost: 0.0042))
                 .outcome(:success)
                 .traced
                 .feedback(O::Feedback.thumbs('run-1', true, 'good, cc carol@example.com'))
                 .build
  end

  def complete(run_id = 'run-1')
    O::EvalRecord.builder(run_id).prompt_digest('0123456789abcdef').model('m').outcome(:success).traced
  end

  def test_object_refs_match_the_rust_golden
    store = O::ObjectStore.memory
    refs = [store.put('key sk-lf-0123456789abcdef0123', 'text/plain'),
            store.put("\x89PNG".b, 'image/png', sensitivity: :public)]

    assert_equal golden('object_ref'), refs.map(&:to_h)
    assert_equal(refs, golden('object_ref').map { |h| O::ObjectRef.from_h(h) })
    assert_equal 'key [REDACTED:langfuse]', store.get_text(refs[0])
    assert_equal "\x89PNG".b, store.get(refs[1])
  end

  def test_the_record_matches_the_rust_golden
    record = sample_record

    assert_equal golden('eval_record'), record.to_h
    assert_equal record, O::EvalRecord.from_h(golden('eval_record'))
    assert_equal record, O::EvalRecord.from_json(JSON.generate(record))
    assert_equal [:snapshot_incomplete], record.completeness
  end

  def test_records_are_only_built_through_the_builder
    assert_raises(NoMethodError) { O::EvalRecord.new(run_id: 'r') }
    refute_respond_to sample_record, :inputs=
  end

  def test_a_run_without_a_prompt_digest_is_prompt_identity_missing
    record = O::EvalRecord.builder('r').model('m').outcome(:success).traced.build

    assert_equal [:prompt_identity_missing], record.completeness
    refute_predicate record, :complete?
    assert_predicate complete.build, :complete?
  end

  def test_every_missing_piece_is_named
    record = O::EvalRecord.builder('r').input_missing('doc', 'could not read /home/eve/a.md').build

    assert_equal O::RECORD_REASONS - [:cross_ledger_collision], record.completeness
    assert_equal O::RecordValue.missing('could not read [REDACTED:local_path]'), record.inputs['doc']
  end

  def test_overwriting_an_input_file_after_the_run_does_not_change_the_referenced_bytes
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'notes.md')
      File.write(path, 'version one')
      store = O::ObjectStore.disk(File.join(dir, 'objects'))
      record = complete.freeze_file('notes', store, path, 'text/markdown').build
      File.write(path, 'version two, longer')
      ref = record.inputs['notes'].object

      assert_equal 'version one', store.get_text(ref)
      assert_equal 11, ref.size
      assert_equal 'version one', O::ObjectStore.disk(File.join(dir, 'objects')).get_text(ref)
    end
  end

  def test_a_file_that_cannot_be_frozen_is_snapshot_incomplete_with_the_path_masked
    record = complete.freeze_file('doc', O::ObjectStore.memory, '/home/eve/gone.md', 'text/markdown').build

    assert_equal [:snapshot_incomplete], record.completeness
    assert_equal 'could not read [REDACTED:local_path]: No such file or directory', record.inputs['doc'].detail
  end

  def test_binary_bodies_are_kept_and_marked_private
    store = O::ObjectStore.memory
    record = complete.freeze_bytes('img', store, [0, 255].pack('C*'), 'image/png', sensitivity: :public)
                     .sensitivity(:public).build

    assert_equal :private, record.sensitivity
    refute record.inputs['img'].object.redacted
  end

  def test_a_damaged_body_is_reported
    backend = O::ObjectStore::MemoryBackend.new
    backend.put('ab', { 'text' => 'x' })
    ref = O::ObjectRef.new(sha256: 'ab', size: 1, media_type: 'text/plain', storage: 'm', sensitivity: :internal,
                           redacted: true)

    assert_raises(O::DamagedObjectError) { O::ObjectStore.new('m', backend).get(ref) }
    assert_nil O::ObjectStore.memory.get(ref)
  end

  def test_feedback_reasons_are_masked_and_replaced_by_name
    record = complete.build

    assert record.add_feedback(O::Feedback.thumbs('run-1', true))
    assert record.add_feedback(O::Feedback.thumbs('run-1', false, 'ask bob@example.com'))
    refute record.add_feedback(O::Feedback.thumbs('other', true))
    assert_equal ['ask [REDACTED:email]'], record.labels.map(&:reason)
  end

  def test_rescrub_masks_records_from_elsewhere
    raw = { 'v' => 1, 'run_id' => 'r', 'outcome' => 'success', 'sensitivity' => 'internal',
            'inputs' => { 'q' => { 'type' => 'inline', 'value' => { 'to' => 'bob@example.com' } } },
            'outputs' => { 'answer' => 'see /home/eve/x' }, 'completeness' => [] }
    record = O::EvalRecord.from_h(raw).rescrub

    assert_equal({ 'to' => '[REDACTED:email]' }, record.inputs['q'].value)
    assert_equal 'see [REDACTED:local_path]', record.outputs['answer']
    assert_equal record, record.rescrub
  end

  def test_text_media_types
    assert O.text_media?('text/markdown; charset=utf-8')
    assert O.text_media?('application/vnd.api+json')
    assert O.text_media?('application/json')
    refute O.text_media?('image/png')
    refute O.text_media?('application/octet-stream')
  end

  # EvalRecorder

  def test_the_recorder_masks_the_answer_whole
    rec = O::EvalRecorder.new('run-1')
    rec.builder { |b| b.input('question', 'hi').model('m').prompt_digest('abc') }
    rec << { 'type' => 'turn_started', 'turn' => 1 }
    rec << { 'type' => 'text_delta', 'text' => 'key sk-ant-api03-' }
    rec << { 'type' => 'text_delta', 'text' => 'abcdefghijklmnopqrstuvwxyz0123456789' }
    rec << { 'type' => 'usage', 'turn' => {}, 'total' => { 'prompt_tokens' => 10, 'completion_tokens' => 5,
                                                           'total_tokens' => 15 } }
    rec << { 'type' => 'run_verdict', 'verdict' => { 'completion' => { 'type' => 'done' } } }
    record = rec.finish

    assert_predicate record, :complete?
    assert_equal :success, record.outcome
    assert_equal 'key [REDACTED:anthropic]', record.outputs['answer']
    assert_equal 15, record.usage.total_tokens
  end

  def test_the_last_turn_with_text_is_the_answer
    rec = O::EvalRecorder.new('r', output_field: 'reply')
    [{ 'type' => 'turn_started', 'turn' => 1 }, { 'type' => 'text_delta', 'text' => 'Let me look.' },
     { 'type' => 'turn_finished', 'turn' => 1 }, { 'type' => 'turn_started', 'turn' => 2 },
     { 'type' => 'text_delta', 'text' => 'It is 4.' }, { 'type' => 'turn_finished', 'turn' => 2 },
     { 'type' => 'turn_started', 'turn' => 3 }].each { |e| rec.push(e) }
    record = rec.finish

    assert_equal 'It is 4.', record.outputs['reply']
    assert_includes record.completeness, :outcome_missing
    refute_includes record.completeness, :trace_not_materialized
  end

  def test_errors_and_verdicts_set_the_outcome
    rec = O::EvalRecorder.new('r')
    rec << { 'type' => 'error', 'message' => 'boom', 'retryable' => false }

    assert_equal :failed, rec.finish.outcome
    assert_equal :unfinished, O.outcome_of('completion' => { 'type' => 'unfinished', 'todos' => ['x'] })
    assert_equal :deliverable_invalid, O.outcome_of('completion' => { 'type' => 'done' },
                                                    'deliverable' => { 'status' => 'entry_missing', 'path' => 'o.md' })
    assert_equal :success, O.outcome_of('completion' => { 'type' => 'asked_user' })
    assert_includes O::EvalRecorder.new('r').finish.completeness, :trace_not_materialized
  end
end
