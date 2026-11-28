# frozen_string_literal: true

module Cosmos
  module Llm
    module Evaluate
      # Base error class for all evaluation errors.
      class Error < StandardError; end

      # Raised when an evaluation is configured with invalid arguments.
      class ConfigurationError < Error; end

      # Raised by a metric when the field it scores holds a value of the
      # wrong shape (e.g. a critique metric given something that is not a
      # {CritiqueReport}).
      class MetricError < Error; end

      # Raised when a judge's reply cannot be read as a judgment.
      class JudgeError < Error; end

      # Raised by {Metrics.judge} when the judge gave no verdict: its reply
      # was cut off at the token limit or withheld, or (with
      # +unassessed: :skip+) it assessed none of the criteria.
      #
      # The evaluator records it as an errored row, never as a failed verdict,
      # and still counts the judge's usage toward the evaluator's cost.
      class JudgeSkippedError < JudgeError
        # @return [Judgment] the skipped judgment
        attr_reader :judgment

        # @return [Cosmos::Llm::Usage, nil] what the judge call used
        attr_reader :usage

        # @param message [String] the error message
        # @param judgment [Judgment] the skipped judgment
        # @param usage [Cosmos::Llm::Usage, nil] the judge's usage
        def initialize(message, judgment:, usage: nil)
          @judgment = judgment
          @usage = usage
          super(message)
        end
      end

      # Raised when a dataset file cannot be read. The message names the
      # file and, where the format has lines, the line.
      class DatasetError < Error; end

      # Raised when more examples fail than +max_errors+ allows.
      #
      # Carries the underlying failures so a caller can see what actually went
      # wrong rather than just the count.
      class TooManyErrorsError < Error
        # @return [Array<Hash>] the recorded failures, each with +:example+ and +:error+
        attr_reader :failures

        # @param message [String] the error message
        # @param failures [Array<Hash>] the recorded failures
        def initialize(message, failures: [])
          @failures = failures
          super(message)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
