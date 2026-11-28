# frozen_string_literal: true

require_relative 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'
require 'cosmos/llm/evaluate'

# Conformance runs against scripted replies, one per example, and the health
# marks they write (cosmos-llm-rust-predict/tests/conformance.rs).
class TestConformance < Minitest::Test
  include Cosmos::Llm::TestHelper

  P = Cosmos::Llm::Predict
  E = Cosmos::Llm::Evaluate
  C = E::Conformance

  DESIGNER = '<PANELIST role="designer"><ARTIFACT mime="text/html"><h1>Hi</h1></ARTIFACT></PANELIST>'
  SHIP = '<SHIP round="1" status="shipped"><ARTIFACT mime="text/html"><h1>Hi</h1></ARTIFACT></SHIP>'
  BOTH = '<PANELIST role="critic" score="9"></PANELIST><PANELIST role="copy" score="8"></PANELIST>'
  CRITIC_ONLY = '<PANELIST role="critic" score="9"></PANELIST>'

  def panel
    seats = { 'designer' => 0.0, 'critic' => 0.6, 'copy' => 0.4 }
    E::Panel.new(judges: seats.map { |role, weight| E::JudgeSpec.new(role: role, weight: weight) })
  end

  def render
    ->(inputs) { [{ role: 'user', content: inputs[:brief].to_s }] }
  end

  def protocol
    P::Protocol.critique(panel, render: render)
  end

  def run_text(panelists, composite, tail)
    "<CRITIQUE_RUN scale=\"10\"><ROUND n=\"1\">#{DESIGNER}#{panelists}<ROUND_END n=\"1\" " \
      "composite=\"#{composite}\" must_fix=\"0\" decision=\"ship\"></ROUND_END></ROUND>#{tail}</CRITIQUE_RUN>"
  end

  def clean
    run_text(BOTH, '8.6', SHIP)
  end

  def devset(count)
    Array.new(count) { |i| P::Example.new(brief: "brief #{i}").with_inputs(:brief) }
  end

  # A failed call is not retried, so each scripted reply is one example.
  def scripted
    Cosmos::Llm.new(:scripted).with_transport(max_retries: 0)
  end

  # One example at a time, so the scripted replies line up with the devset.
  def conformance(**options)
    P::Conformance.new(protocol, client: scripted, threads: 1, **options)
  end

  def test_a_clean_critique_reply_ships
    assert_equal C::Observation.complete, protocol.observe(clean)
  end

  def test_one_warning_after_a_clean_result_is_degraded_not_shipped
    seen = protocol.observe(run_text(BOTH, '8.6', SHIP + SHIP))

    assert_equal C::ResultState.complete, seen.result
    assert_equal 1, seen.warnings.length
    assert_equal :warning, C.classify(seen).reason
  end

  def test_host_warnings_and_missing_roles_count
    seen = protocol.observe(run_text(BOTH, '9.9', SHIP))

    assert_includes seen.warnings.first, 'composite_mismatch'
    seen = protocol.observe(run_text(CRITIC_ONLY, '9', SHIP))

    assert_empty seen.warnings
    assert_equal C::ResultState.incomplete(['copy']), seen.result
  end

  def test_a_run_classifies_every_example_in_devset_order
    broken = '<CRITIQUE_RUN scale="10"><ROUND n="1"></PANELIST></ROUND></CRITIQUE_RUN>'
    script = stub_replies(clean, run_text(BOTH, '8.6', SHIP + SHIP), run_text(CRITIC_ONLY, '9', SHIP),
                          run_text(BOTH, '8.6', ''), broken, error(:server, '503 from upstream'), clean)
    report = conformance(model: 'mock-model').run(devset(7))

    assert_equal %w[mock-model critique], [report.model, report.module_name]
    assert_equal(%w[shipped warning incomplete_result no_result parse_error error shipped],
                 report.rows.map { |r| r.outcome.reason_name })
    assert_includes report.rows[5].outcome.detail, '503'
    assert_equal [2, 3, 2, 5], [report.shipped, report.degraded, report.failed, report.clean]
    assert_equal E::Ratchet::DailyStat.new(date: '2026-11-27', runs: 7, shipped: 2, clean: 5),
                 E::Ratchet::DailyStat.from_report('2026-11-27', report)
    assert_equal 'brief 0', script.requests.first.messages.first[:content]
  end

  def test_a_degraded_run_marks_the_model_and_a_failed_call_does_not
    health = Cosmos::Llm::ModelHealth.new(clock: -> { 1_000 })
    stub_replies(error(:server), clean)
    failing = conformance(model_id: 'model-a').run(devset(2))

    assert_nil P::Conformance.record_health(health, failing, ttl: 3600)
    refute health.degraded?('model-a')

    stub_replies(clean, run_text(BOTH, '8.6', SHIP + SHIP))
    report = conformance(model_id: 'model-a').run(devset(2))
    mark = P::Conformance.record_health(health, report, ttl: 3600)

    assert_equal [:conformance, 'warning', 3_601_000], [mark.source, mark.reason, mark.expires_at_ms]
    assert_includes mark.detail, 'SHIP'
    assert_equal 'model-b', health.first_healthy(%w[model-a model-b])
  end

  def test_a_custom_protocol_reads_its_own_result
    grammar = P::Tagged::Grammar.new(top: ['answer'], tags: [P::Tagged::TagSpec.text('answer')])
    read = lambda do |events|
      events.any? { |e| e.is_a?(P::Tagged::Close) && e.tag == 'answer' } ? C::Observation.complete : C::Observation.new
    end
    custom = P::Protocol.new('answer', grammar, render: render, read: read)
    stub_replies('<answer>4</answer>', 'four')
    report = P::Conformance.new(custom, client: scripted, threads: 1).run(devset(2))

    assert_equal 1, report.shipped
    assert_equal C::Outcome.failed(:no_result), report.rows[1].outcome
    refute_empty report.model
  end

  def test_concurrent_runs_keep_devset_order
    stub_replies(*Array.new(6) { clean })
    report = P::Conformance.new(protocol, client: scripted, threads: 3).run(devset(6))

    assert_equal (0..5).to_a, report.rows.map(&:index)
    assert_equal 6, report.shipped
  end
end
