# frozen_string_literal: true

require_relative 'test_helper'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'cosmos/llm/evaluate/rake_task'

# Suites, the CI runner, and the rake task.
class TestCI < Minitest::Test
  Evaluate = Cosmos::Llm::Evaluate

  CASES = <<~JSONL
    {"name": "two", "inputs": {"question": "2+2?"}, "expected_output": {"answer": "4"}}
    {"name": "three", "inputs": {"question": "3+3?"}, "expected_output": {"answer": "6"}}
  JSONL

  # A suite file: answers 2+2 right and 3+3 wrong, so the pass rate is 0.5.
  def suite_source(class_name, threshold)
    <<~RUBY
      class #{class_name} < Cosmos::Llm::Evaluate::Suite
        dataset 'cases.jsonl'
        program { ->(question:) { Cosmos::Llm::Predict::Prediction.new(answer: question == '2+2?' ? '4' : '7') } }
        metric Cosmos::Llm::Evaluate::Metrics.exact_match(:answer)
        threshold #{threshold}
        repetitions 2
      end
    RUBY
  end

  def with_suites
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'cases.jsonl'), CASES)
      yield dir
    end
  end

  def define_rake(dir)
    Rake.application = Rake::Application.new
    Evaluate::RakeTask.new do |task|
      task.pattern = File.join(dir, '*_eval.rb')
      task.report_dir = File.join(dir, 'reports')
    end
  end

  def test_suite_names_and_settings
    with_suites do |dir|
      File.write(File.join(dir, 'named_eval.rb'), suite_source('CiNamingEvaluation', 0.4))
      require File.join(dir, 'named_eval.rb')

      assert_equal 'ci_naming', CiNamingEvaluation.suite_name
      assert_same CiNamingEvaluation, Evaluate::Suite.find('CiNamingEvaluation')
      assert_same CiNamingEvaluation, Evaluate::Suite.find('ci_naming')
      assert_equal 2, CiNamingEvaluation.repetitions
      assert_equal 1.0, CiNamingEvaluation.pass_score
      assert_raises(Evaluate::ConfigurationError) { Evaluate::Suite.find('nope') }
    end
  end

  def test_the_rake_task_exits_1_below_the_threshold_and_writes_a_report
    with_suites do |dir|
      File.write(File.join(dir, 'failing_eval.rb'), suite_source('CiFailingEvaluation', 0.75))
      define_rake(dir)

      error = assert_raises(SystemExit) do
        capture_io { Rake::Task['cosmos_llm:eval'].invoke('ci_failing') }
      end

      assert_equal 1, error.status
      report = JSON.parse(File.read(File.join(dir, 'reports', 'ci_failing.json')))
      assert_equal 1, report['v']
      refute report['passed']
      assert_in_delta 0.5, report['pass_rate']
      assert_equal 4, report['rows']
      assert_equal(%w[two two three three], report['results'].map { |r| r['name'] })
      assert_equal([0, 1, 0, 1], report['results'].map { |r| r['trial'] })
    end
  end

  def test_the_rake_task_passes_at_or_above_the_threshold
    with_suites do |dir|
      File.write(File.join(dir, 'passing_eval.rb'), suite_source('CiPassingEvaluation', 0.5))
      define_rake(dir)

      out, = capture_io { Rake::Task['cosmos_llm:eval'].invoke('ci_passing') }

      assert_match(/ci_passing: PASS pass rate 50\.0% \(threshold 50\.0%\)/, out)
      assert JSON.parse(File.read(File.join(dir, 'reports', 'ci_passing.json')))['passed']
    end
  end

  def test_a_threshold_argument_overrides_the_suite
    with_suites do |dir|
      File.write(File.join(dir, 'override_eval.rb'), suite_source('CiOverrideEvaluation', 0.5))
      define_rake(dir)

      error = assert_raises(SystemExit) do
        capture_io { Rake::Task['cosmos_llm:eval'].invoke('ci_override', '0.9') }
      end
      assert_equal 1, error.status
    end
  end

  def test_the_process_exit_status_is_1_from_the_command_line
    with_suites do |dir|
      File.write(File.join(dir, 'process_eval.rb'), suite_source('CiProcessEvaluation', 0.75))
      File.write(File.join(dir, 'Rakefile'), <<~RUBY)
        require 'cosmos/llm/evaluate/rake_task'
        Cosmos::Llm::Evaluate::RakeTask.new { |t| t.pattern = '*_eval.rb' }
      RUBY
      libs = $LOAD_PATH.select { |path| path.include?('cosmos-llm-ruby') }.flat_map { |path| ['-I', path] }

      _out, status = Open3.capture2e(RbConfig.ruby, *libs, '-rrake', '-e',
                                     'Rake.application.run(["cosmos_llm:eval[ci_process]"])', chdir: dir)

      assert_equal 1, status.exitstatus
      assert_path_exists File.join(dir, 'tmp', 'evals', 'ci_process.json')
    end
  end
end
