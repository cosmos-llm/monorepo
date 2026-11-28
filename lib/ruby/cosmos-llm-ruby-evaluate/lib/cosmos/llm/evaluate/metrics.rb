# frozen_string_literal: true

module Cosmos
  module Llm
    module Evaluate
      # Ready-made metric functions.
      #
      # A metric takes a labeled {Cosmos::Llm::Predict::Example} and a
      # {Cosmos::Llm::Predict::Prediction} and returns a number, usually in
      # 0.0..1.0. Anything responding to +call+ with that shape works, so these
      # are a convenience rather than a requirement.
      #
      # Each builder here returns a lambda bound to a field name, since a metric
      # has to know which field it is scoring.
      #
      # @example
      #   metric = Metrics.exact_match(:answer)
      #   metric.call(example, prediction)  # => 1.0 or 0.0
      module Metrics
        # Characters stripped from both sides before comparison.
        PUNCTUATION = /[[:punct:]]/.freeze

        # Words ignored when comparing token sets.
        STOP_WORDS = %w[a an the].freeze

        module_function

        # Scores 1.0 when the field matches the label exactly after normalization.
        #
        # Normalization lowercases, strips punctuation, collapses whitespace, and
        # drops leading articles — the differences that almost never matter when
        # checking whether a model got the answer right.
        #
        # @param field [Symbol] the field to compare
        # @param normalize [Boolean] whether to normalize before comparing
        # @return [Proc] a metric
        # @example
        #   Metrics.exact_match(:answer)
        def exact_match(field = :answer, normalize: true)
          lambda do |example, prediction|
            expected = value_of(example, field)
            actual = value_of(prediction, field)
            return 0.0 if expected.nil? || actual.nil?

            if normalize
              normalize_text(expected) == normalize_text(actual) ? 1.0 : 0.0
            else
              expected.to_s == actual.to_s ? 1.0 : 0.0
            end
          end
        end

        # Scores the token-level F1 between the field and its label.
        #
        # Useful where exact match is too strict — a correct answer phrased
        # differently, or one carrying extra words.
        #
        # @param field [Symbol] the field to compare
        # @return [Proc] a metric returning a score in 0.0..1.0
        # @example
        #   Metrics.f1(:answer)
        def f1(field = :answer)
          lambda do |example, prediction|
            expected = tokenize(value_of(example, field))
            actual = tokenize(value_of(prediction, field))
            next 0.0 if expected.empty? || actual.empty?

            overlap = count_overlap(expected, actual)
            next 0.0 if overlap.zero?

            precision = overlap.to_f / actual.length
            recall = overlap.to_f / expected.length
            (2 * precision * recall) / (precision + recall)
          end
        end

        # Scores 1.0 when the label appears anywhere in the field.
        #
        # @param field [Symbol] the field to search
        # @return [Proc] a metric
        # @example
        #   Metrics.contains(:answer)
        def contains(field = :answer)
          lambda do |example, prediction|
            expected = value_of(example, field)
            actual = value_of(prediction, field)
            next 0.0 if expected.nil? || actual.nil?

            normalize_text(actual).include?(normalize_text(expected)) ? 1.0 : 0.0
          end
        end

        # Scores the fraction of expected list items the prediction found.
        #
        # Order is ignored and duplicates are collapsed, which is what you want
        # for a set of extracted entities or tags.
        #
        # @param field [Symbol] the array field to compare
        # @return [Proc] a metric returning a score in 0.0..1.0
        def set_overlap(field = :answer)
          lambda do |example, prediction|
            expected = Array(value_of(example, field)).map { |item| normalize_text(item) }.uniq
            actual = Array(value_of(prediction, field)).map { |item| normalize_text(item) }.uniq
            next 0.0 if expected.empty?

            (expected & actual).length.to_f / expected.length
          end
        end

        # Scores the fraction of a prediction's quotes that appear in the source.
        #
        # This is the metric for extraction work: the prediction carries claims
        # with an +evidence+ quote attached to each, and the score is how many
        # of those quotes are actually in the document. A model that invents
        # support scores low even when its claims sound right, which is the
        # failure no answer-comparison metric detects.
        #
        # Unlike {contains}, comparison is a contiguous substring match after
        # Unicode-aware normalization, so a quote survives markdown conversion
        # and line rewrapping but a claim stitched together from scattered
        # words does not. See {Evidence} for what is and is not forgiven.
        #
        # A prediction carrying no quotes scores 1.0 by default: an extraction
        # that correctly found nothing has invented nothing. Pass
        # +empty_score: 0.0+ where a missing quote should count against it.
        #
        # @param field [Symbol] the prediction field holding the extracted
        #   structure to check
        # @param source [Symbol] the example field holding the source document
        # @param key [String] the field name holding quotes
        # @param empty_score [Float] the score when the prediction has no quotes
        # @return [Proc] a metric returning a score in 0.0..1.0
        # @example
        #   Metrics.grounded(:findings, source: :document)
        def grounded(field = :answer, source: :document, key: 'evidence', empty_score: 1.0)
          lambda do |example, prediction|
            text = value_of(example, source)
            extracted = value_of(prediction, field)
            next 0.0 if text.nil? || extracted.nil?

            quotes = Evidence.collect(extracted, key: key)
            next empty_score if quotes.empty?

            supported = quotes.count { |(_path, quote)| Evidence.present?(quote, text) }
            supported.to_f / quotes.length
          end
        end

        # Scores a prediction with an LLM judge: one request per example
        # grades every criterion (see {Judge}).
        #
        # The score is the fraction of criteria that passed. With
        # +unassessed: :fail+ (the default) a criterion the judge could not
        # decide counts as not passed; with +:skip+ it is left out of the
        # fraction, and a judgment that assessed nothing raises.
        #
        # A judge reply that was cut off or withheld is not a verdict: the
        # metric raises {JudgeSkippedError}, so the evaluator records an
        # errored row rather than a failed one.
        #
        # Returns a {Score}, so the evaluator puts the judge's usage on the
        # evaluator side of the cost split and keeps the {Judgment} on the row.
        #
        # @param criteria [Array, Hash] what to grade (see {Judge#initialize})
        # @param field [Symbol] the prediction field holding the answer
        # @param reference [Symbol, nil] the example field holding the expected
        #   answer; nil sends none
        # @param task [Boolean, Symbol] true sends the example's inputs as the
        #   task, a Symbol sends that example field, false sends none
        # @param unassessed [Symbol] +:fail+ or +:skip+
        # @param judge [Judge, nil] a prebuilt judge; otherwise one is built
        #   from +criteria+ and +options+
        # @param options [Hash] passed to {Judge#initialize} (+client:+,
        #   +model:+, +role:+, ...)
        # @return [Proc] a metric returning a {Score}
        # @raise [ConfigurationError] for an unknown +unassessed+ mode
        # @example
        #   Metrics.judge(criteria: { correct: 'Agrees with the reference' }, reference: :answer,
        #                 client: judge_client)
        def judge(criteria: nil, field: :answer, reference: nil, task: true, unassessed: :fail, judge: nil, **options)
          unless %i[fail skip].include?(unassessed)
            raise ConfigurationError, "unassessed: must be :fail or :skip, got #{unassessed.inspect}"
          end

          grader = judge || Judge.new(criteria: criteria, **options)
          lambda do |example, prediction|
            task_value = case task
                         when true then example.respond_to?(:inputs) ? example.inputs : nil
                         when false, nil then nil
                         else value_of(example, task)
                         end
            score = grader.grade(answer: value_of(prediction, field),
                                 reference: reference && value_of(example, reference), task: task_value)
            judged_score(score, unassessed, grader.criteria.length)
          end
        end

        # @api private
        def judged_score(score, unassessed, total)
          judgment = score.detail
          if judgment.skipped?
            raise JudgeSkippedError.new("no verdict: #{judgment.notes}", judgment: judgment, usage: score.usage)
          end

          denominator = unassessed == :fail ? total : judgment.assessed.length
          if denominator.zero?
            raise JudgeSkippedError.new('the judge assessed none of the criteria', judgment: judgment,
                                                                                   usage: score.usage)
          end

          Score.new(value: judgment.passed.length.to_f / denominator, usage: score.usage, detail: judgment)
        end

        # Lints a text field with a {Lint::Linter} (the Rust +metrics::lint+).
        #
        # Scores {Lint.score}, +1 - Σ weight(severity)+ floored at zero, or
        # with +gate: true+ scores 1.0 when there is no P0 finding and 0.0
        # otherwise. A non-string field is linted as its JSON text; a missing
        # field scores zero.
        #
        # @param field [Symbol] the prediction field to lint
        # @param linter [Lint::Linter, nil] defaults to {Lint::Linter.default}
        # @param rules [Array<Lint::Rule, Hash>, nil] rules replacing the
        #   default pack, when no linter is given
        # @param gate [Boolean] score as a no-P0 gate
        # @return [Proc] a metric
        # @example
        #   Metrics.lint(:copy, gate: true)
        def lint(field = :answer, linter: nil, rules: nil, gate: false)
          linter ||= rules ? Lint::Linter.new(rules) : Lint::Linter.default
          lambda do |_example, prediction|
            value = value_of(prediction, field)
            next 0.0 if value.nil?

            findings = linter.run(value.is_a?(String) ? value : JSON.generate(value))
            next(Lint.count(findings, :p0).zero? ? 1.0 : 0.0) if gate

            Lint.score(findings)
          end
        end

        # The chosen round's composite as a fraction of the panel's scale,
        # read from a {CritiqueReport} (or its hash) the program put in
        # +field+ (the Rust +metrics::critique_composite+). +Predict::Critique+
        # puts one in its prediction's +critique+ field.
        #
        # A failed run, or a chosen round no judge scored, scores zero; a
        # missing field scores zero. Pair it with {critique_no_blockers} to
        # gate a devset on "no blocking items" separately from the score.
        #
        # @param field [Symbol] the prediction field holding the report
        # @return [Proc] a metric
        # @raise [MetricError] (when scoring) for a field that is not a report
        def critique_composite(field = :critique)
          lambda do |_example, prediction|
            report = critique_report(prediction, field)
            next 0.0 if report.nil? || report.composite.nil?

            (report.composite / report.scale).clamp(0.0, 1.0)
          end
        end

        # 1.0 when the chosen round of a recorded critique run has no
        # must-fix items, else 0.0; a failed run scores zero (the Rust
        # +metrics::critique_no_blockers+). See {critique_composite}.
        #
        # @param field [Symbol] the prediction field holding the report
        # @return [Proc] a metric
        def critique_no_blockers(field = :critique)
          lambda do |_example, prediction|
            critique_report(prediction, field)&.must_fix_count&.zero? ? 1.0 : 0.0
          end
        end

        # @api private
        def critique_report(prediction, field)
          value = value_of(prediction, field)
          return nil if value.nil?
          return value if value.is_a?(CritiqueReport)

          CritiqueReport.from_h(value)
        rescue KeyError, TypeError, ArgumentError, NoMethodError => e
          raise MetricError, "field '#{field}' is not a critique report: #{e.message}"
        end

        # How fully the model's scorecard in +field+ reports compliance with
        # +rubric+ (the Rust +metrics::rubric_adherence+).
        #
        # The field holds either the reply text, searched for a
        # +<scorecard>+ block, or the scorecard itself ({Scorecard} or its
        # hash). Scores {Coverage#adherence}, the fraction of rules covered by
        # a row that did not fail, or with +gate: true+ 1.0 only when the
        # coverage is +pass+ (or +skipped+). A missing field or scorecard
        # scores zero; an empty rubric scores 1.0.
        #
        # This measures what the model *reported*, not what it did: a model
        # can claim a rule it broke. Pair it with {judge} or {lint}.
        #
        # @param field [Symbol] the prediction field holding the reply or card
        # @param rubric [Rubric, Hash, nil] the rubric; or give +rules:+
        # @param rules [Array<RubricRule, Hash>, nil] the rubric's rules
        # @param gate [Boolean] score 1.0 only on a +pass+
        # @return [Proc] a metric
        # @raise [ConfigurationError] when neither +rubric+ nor +rules+ is given
        # @raise [MetricError] (when scoring) for a field that is neither text nor a scorecard
        # @example
        #   Metrics.rubric_adherence(:reply, rules: [{ 'id' => 'tone', 'assertion' => 'Plain words' }])
        def rubric_adherence(field = :answer, rubric: nil, rules: nil, gate: false)
          raise ConfigurationError, 'rubric_adherence needs rubric: or rules:' if rubric.nil? && rules.nil?

          rubric = Rubric.from_h(rubric) if rubric.is_a?(Hash)
          rubric ||= Rubric.new(rules: rules)
          lambda do |_example, prediction|
            coverage = rubric_coverage(rubric, value_of(prediction, field), field)
            next coverage.adherence unless gate

            %w[pass skipped].include?(coverage.status) ? 1.0 : 0.0
          end
        end

        # @api private
        def rubric_coverage(rubric, value, field)
          case value
          when nil then RubricCoverage.check(rubric, nil)
          when String then RubricCoverage.check_output(rubric, value)
          when Scorecard then RubricCoverage.check(rubric, value)
          when Hash then RubricCoverage.check(rubric, Scorecard.from_h(value))
          else raise MetricError, "field '#{field}' is neither text nor a scorecard"
          end
        rescue ArgumentError, KeyError => e
          raise MetricError, "field '#{field}' is neither text nor a scorecard: #{e.message}"
        end

        # Builds a metric that passes only when every supplied metric passes.
        #
        # @param metrics [Array<#call>] the metrics to combine
        # @param threshold [Float] the score each must reach
        # @return [Proc] a metric scoring 1.0 or 0.0
        # @example
        #   Metrics.all_of(Metrics.exact_match(:answer), Metrics.contains(:citation))
        def all_of(*metrics, threshold: 1.0)
          lambda do |example, prediction|
            metrics.all? { |metric| metric.call(example, prediction).to_f >= threshold } ? 1.0 : 0.0
          end
        end

        # Averages several metrics, optionally weighted.
        #
        # @param metrics [Array<#call>] the metrics to average
        # @param weights [Array<Numeric>, nil] one weight per metric
        # @return [Proc] a metric returning the weighted mean
        # @raise [ConfigurationError] if weights are given but do not match
        def average(*metrics, weights: nil)
          if weights && weights.length != metrics.length
            raise ConfigurationError,
                  "Got #{weights.length} weights for #{metrics.length} metrics"
          end

          effective = weights || Array.new(metrics.length, 1.0)
          total = effective.sum.to_f

          lambda do |example, prediction|
            next 0.0 if total.zero?

            metrics.each_with_index.sum { |metric, index| metric.call(example, prediction).to_f * effective[index] } / total
          end
        end

        # Reads a field from an example or prediction.
        #
        # @param record [#[]] an example or prediction
        # @param field [Symbol] the field name
        # @return [Object, nil] the value
        def value_of(record, field)
          return record[field] if record.respond_to?(:[])

          nil
        end

        # Lowercases, strips punctuation, drops articles, collapses whitespace.
        #
        # @param text [Object] the value to normalize
        # @return [String] the normalized text
        def normalize_text(text)
          words = text.to_s.downcase.gsub(PUNCTUATION, ' ').split
          stripped = words.reject { |word| STOP_WORDS.include?(word) }
          (stripped.empty? ? words : stripped).join(' ')
        end

        # @param text [Object] the value to tokenize
        # @return [Array<String>] normalized tokens
        def tokenize(text)
          normalize_text(text).split
        end

        # Counts shared tokens, respecting multiplicity.
        #
        # @param expected [Array<String>] the expected tokens
        # @param actual [Array<String>] the predicted tokens
        # @return [Integer] the number of overlapping tokens
        def count_overlap(expected, actual)
          remaining = actual.tally
          expected.count do |token|
            next false unless remaining[token].to_i.positive?

            remaining[token] -= 1
            true
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
