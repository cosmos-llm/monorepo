# frozen_string_literal: true

require_relative 'test_helper'
require 'json'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

# Refine against scripted replies: lint findings go back as feedback until no
# P0 finding is left.
class TestRefine < Minitest::Test
  include Cosmos::Llm::TestHelper

  P = Cosmos::Llm::Predict
  JsonAdapter = P::Adapters::JsonAdapter

  def copy(text, **options)
    reply(JSON.generate('copy' => text), **options)
  end

  def predictor(signature = P.repair_inputs('brief -> copy'))
    P::Predict.new(signature, client: Cosmos::Llm.new(:scripted), adapter: JsonAdapter.new)
  end

  def refine(rounds, **options)
    P::Refine.new(predictor, field: :copy, target: 'landing copy', max_rounds: rounds, **options)
  end

  def prompt(script, index)
    script.requests[index].messages.map { |m| m.respond_to?(:text) ? m.text : m[:content].to_s }.join("\n")
  end

  def test_stops_as_soon_as_no_p0_is_left_and_reports_rounds
    script = stub_replies(copy('Builds are 10x faster. TODO: pricing', usage: usage(prompt_tokens: 10)),
                          copy('Lorem ipsum for now.', usage: usage(prompt_tokens: 10)),
                          copy('Builds finish in four minutes.', usage: usage(prompt_tokens: 10)))

    prediction = refine(5).call(brief: 'a build tool')

    assert_equal 'Builds finish in four minutes.', prediction.copy
    assert_equal 3, script.requests.length
    assert_equal 3, prediction.refine_rounds
    assert prediction.refine_clean
    assert_equal [], prediction.refine_findings
    assert_equal 30, prediction.usage.prompt_tokens

    refute_includes prompt(script, 0), '<lint'
    second = prompt(script, 1)
    # The JSON adapter sends inputs as a JSON object, so quotes arrive escaped.
    assert_includes second, JSON.generate('<lint target="landing copy">')[1..-2]
    assert_includes second, '[P0] invented-metric'
    assert_includes second, 'Builds are 10x faster. TODO: pricing'
    assert_includes prompt(script, 2), '[P0] filler-copy'
  end

  def test_a_clean_first_draft_costs_one_call
    script = stub_replies(copy('Builds finish in four minutes.'))

    prediction = refine(3).call(brief: 'a build tool')

    assert_equal 1, script.requests.length
    assert_equal 1, prediction.refine_rounds
  end

  def test_out_of_rounds_returns_the_round_with_fewest_blockers
    stub_replies(copy('TODO lorem ipsum 10x faster'), copy('TODO only'), copy('lorem ipsum and TODO'))

    prediction = refine(3).call(brief: 'a build tool')

    assert_equal 'TODO only', prediction.copy
    assert_equal 3, prediction.refine_rounds
    refute prediction.refine_clean
    assert_equal 'unresolved-placeholder', prediction.refine_findings[0]['id']
  end

  def test_p1_findings_alone_do_not_trigger_a_repair
    script = stub_replies(copy('An amazing tool.'))
    linter = Cosmos::Llm::Evaluate::Lint::Linter.new(
      [{ 'id' => 'hype', 'severity' => 'p1', 'patterns' => ['(?i)amazing'], 'message' => 'Hype.' }]
    )

    plain = predictor(Cosmos::Llm::Signature.parse('brief -> copy'))
    prediction = P::Refine.new(plain, field: :copy, linter: linter).call(brief: 'x')

    assert_equal 1, script.requests.length
    assert prediction.refine_clean
    assert_equal 'hype', prediction.refine_findings[0]['id']
  end

  def test_a_truncated_repair_keeps_the_draft_in_hand
    stub_replies(copy('TODO'), copy('half', finish_reason: 'length'))

    prediction = refine(3).call(brief: 'a build tool')

    assert_equal 'TODO', prediction.copy
    assert_equal 2, prediction.refine_rounds
    refute prediction.refine_clean
    assert_includes prediction.refine_error, 'cut off'
  end

  def test_a_truncated_first_draft_raises
    stub_replies(copy('half', finish_reason: 'length'))

    assert_raises(P::TruncatedError) { refine(3).call(brief: 'a build tool') }
  end

  def test_a_custom_module_gets_feedback_only_if_it_takes_it
    seen = []
    plain = Class.new(P::Module) do
      define_method(:forward) do |brief:|
        seen << brief
        P::Prediction.new(copy: seen.length == 1 ? 'TODO' : 'Done.')
      end
    end
    listening = Class.new(P::Module) do
      define_method(:forward) do |brief:, feedback: '', draft: ''|
        seen << [brief, feedback, draft]
        P::Prediction.new(copy: draft.empty? ? 'TODO' : 'Done.')
      end
    end

    assert_equal 'Done.', P::Refine.new(plain.new, field: :copy).call(brief: 'b').copy
    assert_equal %w[b b], seen
    seen.clear
    assert_equal 'Done.', P::Refine.new(listening.new, field: :copy).call(brief: 'b').copy
    assert_includes seen.last[1], '[P0] unresolved-placeholder'
    assert_equal 'TODO', seen.last[2]
  end

  def test_configuration_is_checked
    assert_raises(P::ConfigurationError) { P::Refine.new(predictor, field: :copy, max_rounds: 0) }
    assert_raises(P::ConfigurationError) { P.repair_inputs('draft -> copy') }
    signature = P.repair_inputs('brief -> copy')
    assert_equal %i[brief draft feedback], signature.input_fields.keys
    refute signature.input_fields[:feedback].required?
  end
end
