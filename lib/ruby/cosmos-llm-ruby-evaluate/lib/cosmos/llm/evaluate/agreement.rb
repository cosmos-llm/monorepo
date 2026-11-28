# frozen_string_literal: true

require_relative 'errors'

module Cosmos
  module Llm
    module Evaluate
      # How often a judge agrees with human labels.
      #
      # An LLM judge is itself a model that can be wrong, so before trusting
      # its pass rate, grade a sample by hand and measure agreement. Raw
      # agreement flatters a judge on a skewed sample (one that says "passed"
      # to everything agrees 90% of the time when 90% of answers pass), so
      # {.measure} reports Cohen's kappa too: agreement corrected for chance,
      # 1.0 for perfect, 0.0 for no better than chance.
      #
      # @example
      #   judge_labels = Agreement.labels(result, criterion: :correct)
      #   report = Agreement.measure(judge_labels, human_labels)
      #   report.kappa  # => 0.82
      module Agreement
        # The outcome of {.measure}.
        #
        # - +n+: pairs compared;
        # - +skipped+: pairs left out because either side had no label;
        # - +agreement+: the fraction of pairs that match;
        # - +kappa+: Cohen's kappa;
        # - +confusion+: +{ [judge, human] => count }+.
        Report = Data.define(:n, :skipped, :agreement, :kappa, :confusion) do
          # @return [Hash]
          def to_h
            { 'n' => n, 'skipped' => skipped, 'agreement' => agreement, 'kappa' => kappa,
              'confusion' => confusion.map { |(j, h), c| { 'judge' => j, 'human' => h, 'count' => c } } }
          end
        end

        module_function

        # Compares two aligned label lists. A pair where either label is nil
        # (an unassessed criterion, a skipped judgment) is left out and
        # counted in +skipped+.
        #
        # @param judge [Array] the judge's labels
        # @param human [Array] the human labels, in the same order
        # @return [Report]
        # @raise [ConfigurationError] when the lists differ in length
        def measure(judge, human)
          judge = judge.to_a
          human = human.to_a
          unless judge.length == human.length
            raise ConfigurationError, "Got #{judge.length} judge labels for #{human.length} human labels"
          end

          pairs = judge.zip(human).reject { |j, h| j.nil? || h.nil? }
          Report.new(n: pairs.length, skipped: judge.length - pairs.length,
                     agreement: pairs.empty? ? 0.0 : pairs.count { |j, h| j == h }.to_f / pairs.length,
                     kappa: cohen_kappa(pairs.map(&:first), pairs.map(&:last)), confusion: pairs.tally)
        end

        # Cohen's kappa for two aligned label lists with no nils.
        #
        # When chance agreement is already total (both raters gave one and the
        # same label throughout), kappa is undefined; this returns 1.0, since
        # the raters do agree on every item, and 0.0 for an empty list.
        #
        # @param left [Array] one rater's labels
        # @param right [Array] the other's
        # @return [Float]
        # @raise [ConfigurationError] when the lists differ in length
        def cohen_kappa(left, right)
          raise ConfigurationError, "Got #{left.length} labels for #{right.length}" unless left.length == right.length
          return 0.0 if left.empty?

          n = left.length.to_f
          observed = left.zip(right).count { |a, b| a == b } / n
          left_counts = left.tally
          right_counts = right.tally
          expected = (left_counts.keys | right_counts.keys).sum do |label|
            (left_counts.fetch(label, 0) / n) * (right_counts.fetch(label, 0) / n)
          end
          return 1.0 if expected >= 1.0

          (observed - expected) / (1.0 - expected)
        end

        # The judge's labels from an evaluation result, one per row:
        # +"passed"+ / +"failed"+, nil where there is no verdict.
        #
        # With +criterion:+, the verdict on that criterion (nil when it was
        # unassessed). Without it, whether the row passed at +threshold+, and
        # nil for a row with no judgment or an errored one.
        #
        # @param result [Result] a result scored with {Metrics.judge}
        # @param criterion [String, Symbol, nil] the criterion to read
        # @param threshold [Float] the passing score without a criterion
        # @return [Array<String, nil>]
        def labels(result, criterion: nil, threshold: 1.0)
          result.rows.map do |row|
            judgment = row.detail
            next nil unless judgment.is_a?(Judgment) && !judgment.skipped?

            if criterion
              verdict = judgment.verdict_for(criterion)
              verdict&.assessed? ? verdict.verdict : nil
            elsif !row.error?
              row.score.to_f >= threshold ? 'passed' : 'failed'
            end
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
