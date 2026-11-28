# frozen_string_literal: true

module Cosmos
  module Llm
    module Evaluate
      # The outcome of evaluating a module over a devset.
      #
      # Holds the aggregate score and every per-example row behind it, because
      # the aggregate on its own rarely tells you what to fix. The rows are what
      # you sort to find the worst cases.
      #
      # @example
      #   result = Evaluator.new(metric: metric).call(program, devset)
      #   result.score          # => 0.72
      #   result.failures.first # => the lowest-scoring row
      class Result
        # One evaluated example (one trial of it, with +repetitions:+): what
        # went in, what came out, and what it scored.
        #
        # - +index+: the example's position in the devset;
        # - +trial+: which repetition, from 0;
        # - +task_usage+: what the program's calls used (the prediction's
        #   usage, or the usage a failed call reported);
        # - +evaluator_usage+: what the metric's calls used (a judge);
        # - +detail+: what the metric returned besides the number (a
        #   {Judgment} for a judge).
        Row = Struct.new(:example, :prediction, :score, :error, :index, :trial, :task_usage, :evaluator_usage, :detail,
                         keyword_init: true) do
          # @return [Boolean] whether the module raised on this example
          def error?
            !error.nil?
          end

          # @return [String] string representation
          def to_s
            error? ? "#<Row error=#{error.class}>" : "#<Row score=#{score}>"
          end
        end

        # All trials of one example.
        Trials = Struct.new(:index, :example, :rows, keyword_init: true) do
          # @return [Float] the mean score over the trials
          def score
            rows.empty? ? 0.0 : rows.sum { |row| row.score.to_f } / rows.length
          end

          # @param threshold [Float] the passing score
          # @return [Float] the fraction of trials at or above the threshold
          def pass_rate(threshold: 1.0)
            rows.empty? ? 0.0 : rows.count { |row| row.score.to_f >= threshold }.to_f / rows.length
          end
        end

        # @return [Array<Row>] one row per devset example and trial, in devset
        #   order, trials of an example together
        attr_reader :rows

        # @return [Integer] how many times each example ran
        attr_reader :repetitions

        # Builds a result.
        #
        # @param rows [Array<Row>] the evaluated rows
        # @param repetitions [Integer] how many times each example ran
        def initialize(rows, repetitions: 1)
          @rows = rows
          @repetitions = repetitions
        end

        # The mean score across all examples.
        #
        # Examples that raised count as zero rather than being dropped. A program
        # that crashes on a third of the devset has a real problem, and averaging
        # only over the survivors would hide it.
        #
        # @return [Float] the mean score, or 0.0 for an empty devset
        def score
          return 0.0 if @rows.empty?

          @rows.sum { |row| row.score.to_f } / @rows.length
        end

        # @return [Float] the mean score as a percentage
        def percent
          score * 100
        end

        # @return [Integer] how many rows were evaluated (examples times
        #   repetitions)
        def size
          @rows.length
        end

        # The fraction of rows at or above the threshold. Rows that raised
        # count as not passing.
        #
        # @param threshold [Float] the passing score
        # @return [Float] 0.0 for an empty result
        def pass_rate(threshold: 1.0)
          return 0.0 if @rows.empty?

          passes(threshold: threshold).length.to_f / @rows.length
        end

        # The rows grouped by example, in devset order.
        #
        # @return [Array<Trials>]
        def trials
          @rows.group_by { |row| row.index || row.object_id }.map do |index, rows|
            Trials.new(index: index, example: rows.first.example, rows: rows)
          end
        end

        # Usage split between the program under test and the evaluator (a
        # judge), each summed over every row.
        #
        # @return [Hash{Symbol => Cosmos::Llm::Usage, nil}] +:task+ and
        #   +:evaluator+; nil where nothing reported usage
        def usage
          { task: Cosmos::Llm::Usage.sum(@rows.map(&:task_usage)),
            evaluator: Cosmos::Llm::Usage.sum(@rows.map(&:evaluator_usage)) }
        end

        # The charged cost on each side of {#usage}, in US dollars. nil where
        # no call reported a cost; see {Cosmos::Llm::Usage#cost}.
        #
        # @return [Hash{Symbol => Float, nil}] +:task+ and +:evaluator+
        def cost
          usage.transform_values { |u| u&.cost }
        end

        # @param threshold [Float] the passing score
        # @return [Array<Row>] rows at or above the threshold
        def passes(threshold: 1.0)
          @rows.select { |row| row.score.to_f >= threshold }
        end

        # Rows below the threshold, worst first.
        #
        # @param threshold [Float] the passing score
        # @return [Array<Row>] the failing rows, ascending by score
        def failures(threshold: 1.0)
          @rows.reject { |row| row.score.to_f >= threshold }.sort_by { |row| row.score.to_f }
        end

        # @return [Array<Row>] rows whose example raised
        def errors
          @rows.select(&:error?)
        end

        # @return [Hash] a summary suitable for logging
        def to_h
          {
            score: score,
            size: size,
            passed: passes.length,
            failed: failures.length,
            errored: errors.length
          }
        end

        # A short human-readable summary.
        #
        # @return [String] e.g. "72.0% (36/50 passed, 2 errored)"
        def summary
          detail = "#{passes.length}/#{size} passed"
          detail += ", #{errors.length} errored" unless errors.empty?
          "#{format('%.1f', percent)}% (#{detail})"
        end

        # @return [String] string representation
        def to_s
          "#<Evaluate::Result #{summary}>"
        end
        alias inspect to_s
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
