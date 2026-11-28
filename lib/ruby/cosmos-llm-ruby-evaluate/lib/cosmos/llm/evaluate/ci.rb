# frozen_string_literal: true

require 'fileutils'
require 'json'

require_relative 'errors'
require_relative 'suite'

module Cosmos
  module Llm
    module Evaluate
      # Runs evaluation suites for CI: writes a JSON report per suite and
      # returns an exit status, 0 when every suite's pass rate reaches its
      # threshold and 1 when one does not. +rake cosmos_llm:eval[Name]+
      # ({RakeTask}) is a thin wrapper around {.run}.
      #
      # The report (+v+ {REPORT_VERSION}) holds the suite name, whether it
      # passed, the threshold, pass rate, mean score, row counts, usage and
      # charged cost split into +task+ and +evaluator+, and one entry per row
      # with its case name, trial, score, error, and judgment.
      #
      # @example
      #   status = Cosmos::Llm::Evaluate::CI.run('support', report_dir: 'tmp/evals')
      #   exit(status)
      module CI
        # The report format version.
        REPORT_VERSION = 1

        # Where reports go unless told otherwise.
        DEFAULT_REPORT_DIR = 'tmp/evals'

        module_function

        # Runs suites and writes their reports.
        #
        # @param names [Array<String>, String, nil] suite names; nil or empty
        #   runs every registered suite
        # @param report_dir [String] the directory for +<suite>.json+
        # @param threshold [Float, nil] overrides each suite's threshold
        # @param out [IO, nil] where to print one summary line per suite
        # @return [Integer] 0 when every suite passed, 1 otherwise
        # @raise [ConfigurationError] for an unknown suite name, or none registered
        def run(names = nil, report_dir: DEFAULT_REPORT_DIR, threshold: nil, out: $stdout)
          suites = Array(names).compact.reject { |n| n.to_s.empty? }.map { |n| Suite.find(n) }
          suites = Suite.registry if suites.empty?
          raise ConfigurationError, 'No evaluation suites are defined' if suites.empty?

          reports = suites.map do |suite|
            dataset = suite.dataset
            report = report_for(suite, suite.run(dataset: dataset), threshold: threshold, dataset: dataset)
            write(report, report_dir)
            out&.puts(summary_line(report))
            report
          end
          reports.all? { |r| r['passed'] } ? 0 : 1
        end

        # Builds the report for one suite's result.
        #
        # @param suite [Class] the {Suite}
        # @param result [Result] its result
        # @param threshold [Float, nil] overrides the suite's threshold
        # @param dataset [Dataset, Array, nil] the dataset the result came
        #   from, for case names; loads the suite's when nil
        # @return [Hash] the report, string keys
        def report_for(suite, result, threshold: nil, dataset: nil)
          threshold = (threshold || suite.threshold).to_f
          pass_score = suite.pass_score.to_f
          pass_rate = result.pass_rate(threshold: pass_score)
          dataset ||= suite.dataset
          {
            'v' => REPORT_VERSION,
            'suite' => suite.suite_name,
            'passed' => !result.rows.empty? && pass_rate >= threshold,
            'threshold' => threshold,
            'pass_score' => pass_score,
            'pass_rate' => pass_rate,
            'score' => result.score,
            'rows' => result.size,
            'repetitions' => result.repetitions,
            'errored' => result.errors.length,
            'usage' => result.usage.transform_keys(&:to_s).transform_values { |u| u&.to_h },
            'cost' => result.cost.transform_keys(&:to_s),
            'results' => result.rows.map { |row| row_report(row, dataset, pass_score) }
          }
        end

        # @api private
        def row_report(row, dataset, pass_score)
          kase = dataset.respond_to?(:cases) && row.index ? dataset.cases[row.index] : nil
          {
            'index' => row.index, 'trial' => row.trial, 'name' => kase&.name, 'score' => row.score.to_f,
            'passed' => row.score.to_f >= pass_score,
            'error' => row.error && { 'class' => row.error.class.name, 'message' => row.error.message },
            'judgment' => row.detail.respond_to?(:to_h) ? row.detail.to_h : nil
          }.compact
        end

        # Writes a report to +<report_dir>/<suite>.json+.
        #
        # @param report [Hash]
        # @param report_dir [String]
        # @return [String] the path written
        def write(report, report_dir)
          FileUtils.mkdir_p(report_dir)
          path = File.join(report_dir, "#{report['suite']}.json")
          File.write(path, "#{JSON.pretty_generate(report)}\n")
          path
        end

        # @param report [Hash]
        # @return [String] e.g. "support: PASS pass rate 93.3% (threshold 90.0%), 1 errored"
        def summary_line(report)
          line = "#{report['suite']}: #{report['passed'] ? 'PASS' : 'FAIL'} " \
                 "pass rate #{format('%.1f', report['pass_rate'] * 100)}% " \
                 "(threshold #{format('%.1f', report['threshold'] * 100)}%)"
          report['errored'].zero? ? line : "#{line}, #{report['errored']} errored"
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
