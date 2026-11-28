# frozen_string_literal: true

require_relative 'test_helper'

# Repeated trials, pass rate, and the task / evaluator usage split.
class TestRepetitions < Minitest::Test
  Evaluate = Cosmos::Llm::Evaluate
  Example = Cosmos::Llm::Predict::Example
  Usage = Cosmos::Llm::Usage

  # Answers right on odd calls only, and reports usage on each.
  class FlakyProgram < Cosmos::Llm::Predict::Module
    def initialize
      super
      @calls = 0
      @mutex = Mutex.new
    end

    def forward(**)
      call = @mutex.synchronize { @calls += 1 }
      Cosmos::Llm::Predict::Prediction.new(answer: call.odd? ? '4' : 'five').tap do |prediction|
        prediction.usage = Usage.new(prompt_tokens: 10, completion_tokens: 1, cost: 0.01)
      end
    end
  end

  def devset
    [Example.new(question: '2+2?', answer: '4').with_inputs(:question)]
  end

  def test_each_example_runs_repetitions_times
    result = Evaluate.run(FlakyProgram.new, devset, metric: Evaluate::Metrics.exact_match(:answer),
                                                    repetitions: 4, threads: 1)

    assert_equal 4, result.size
    assert_equal 4, result.repetitions
    assert_equal [0, 1, 2, 3], result.rows.map(&:trial)
    assert_equal [0, 0, 0, 0], result.rows.map(&:index)
    assert_in_delta 0.5, result.pass_rate
    assert_equal 1, result.trials.length
    assert_in_delta 0.5, result.trials.first.pass_rate
    assert_equal 40, result.usage[:task].prompt_tokens
    assert_in_delta 0.04, result.cost[:task]
    assert_nil result.cost[:evaluator]
  end

  def test_a_metric_score_carries_evaluator_usage
    metric = lambda do |_example, _prediction|
      Evaluate::Score.new(value: 1.0, usage: Usage.new(prompt_tokens: 7, completion_tokens: 2), detail: :why)
    end
    result = Evaluate.run(ScriptedProgram.new('2+2?' => '4'), devset, metric: metric, repetitions: 2)

    assert_equal 14, result.usage[:evaluator].prompt_tokens
    assert_equal %i[why why], result.rows.map(&:detail)
    assert_in_delta 1.0, result.pass_rate
  end

  def test_repetitions_must_be_positive
    assert_raises(Evaluate::ConfigurationError) do
      Evaluate::Evaluator.new(metric: Evaluate::Metrics.f1, repetitions: 0)
    end
  end
end
