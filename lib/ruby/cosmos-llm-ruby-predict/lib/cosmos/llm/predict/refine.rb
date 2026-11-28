# frozen_string_literal: true

require 'json'

require_relative 'module'
require_relative 'errors'

module Cosmos
  module Llm
    # Shared by the feedback loops: {Refine} and {Critique}.
    module Predict
      # The input field {Refine} and {Critique} put the repair prompt in.
      FEEDBACK_FIELD = :feedback

      # The input field {Refine} and {Critique} put the previous draft in.
      DRAFT_FIELD = :draft

      # +signature+ with optional {DRAFT_FIELD} and {FEEDBACK_FIELD} inputs,
      # so a predictor built on it sees a repair prompt. Both default to an
      # empty string on a first attempt.
      #
      # @param signature [Class, String] a signature class or shorthand
      # @return [Class] a derived signature class
      # @raise [ConfigurationError] when the signature already has a field by either name
      # @example
      #   Predict.new(Cosmos::Llm::Predict.repair_inputs('brief -> copy'))
      def self.repair_inputs(signature)
        signature = Cosmos::Llm::Signature.coerce(signature)
        taken = [DRAFT_FIELD, FEEDBACK_FIELD].select { |name| signature.fields.key?(name) }
        raise ConfigurationError, "signature already has a field named #{taken.join(', ')}" unless taken.empty?

        signature.derive do
          input DRAFT_FIELD, String, required: false, default: '',
                                     desc: 'Your previous attempt, which had problems. Empty on a first attempt.'
          input FEEDBACK_FIELD, String, required: false, default: '',
                                        desc: 'What was wrong with the previous attempt, and how to fix it.'
        end
      end

      # The extra inputs +mod+ can take: all of them for a {Predict} (which
      # ignores inputs its signature does not declare) or a +call(**)+ that
      # takes any keyword, otherwise only the keywords its +forward+ or
      # +call+ names. Lets {Refine} and {Critique} offer feedback to a
      # module without breaking one that does not declare it.
      #
      # @api private
      # @param mod [#call]
      # @param extra [Hash{Symbol => Object}]
      # @return [Hash{Symbol => Object}]
      def self.accepted_inputs(mod, extra)
        return extra if mod.is_a?(Predict)

        method = mod.is_a?(Module) ? mod.method(:forward) : mod.method(:call)
        params = method.parameters
        return extra if params.any? { |kind, _| kind == :keyrest }

        names = params.filter_map { |kind, name| name if %i[key keyreq].include?(kind) }
        extra.slice(*names)
      rescue NameError
        extra
      end

      # Re-runs a module with lint findings as feedback until no P0 finding
      # is left. The Ruby half of the Rust +Refine+.
      #
      # Each round lints one output field with a linter (an
      # +Evaluate::Lint::Linter+ from cosmos-llm-evaluate, or anything whose
      # +run(text)+ returns findings that respond to +p0?+, +weight+ and
      # +to_h+). A clean round (no P0 findings) ends the loop. Otherwise the
      # findings are rendered by +Evaluate::Lint.repair_message+ and the
      # module is called again with two extra inputs: the prompt under
      # {FEEDBACK_FIELD} and the rejected text under {DRAFT_FIELD}. Build a
      # predictor's signature with {Predict.repair_inputs} so it sees them; a
      # custom module gets them only if its +forward+ takes them.
      #
      # A round costs one call and no judge, so this is the cheap first line
      # of defence against filler, placeholders and invented numbers. It sits
      # next to {BestOfN} as a composable module, and is cheaper than
      # {Critique}.
      #
      # When the rounds run out, the best round is returned: fewest P0
      # findings, then lowest weighted penalty, the later round on a tie. A
      # round whose call raises after an earlier round succeeded (a
      # {TruncatedError}, {RefusedError}, parse failure, ...) ends the loop
      # with what is in hand; a failing first round raises.
      #
      # The returned prediction gains +refine_rounds+ (calls made),
      # +refine_clean+ (no P0 finding left), +refine_findings+ (what is
      # left, as the findings' hashes), and +refine_error+ when a later round
      # failed. Its usage is the total across rounds.
      #
      # Needs cosmos-llm-evaluate (for the linter and repair prompt), which
      # this gem does not depend on; it is loaded on first use.
      #
      # @example
      #   copy = Predict.new(Cosmos::Llm::Predict.repair_inputs('brief -> copy'))
      #   refine = Refine.new(copy, linter: Cosmos::Llm::Evaluate::Lint::Linter.default, field: :copy,
      #                       target: 'landing copy')
      #   refine.call(brief: 'a CLI tool').refine_rounds  # => 1 or 2
      class Refine < Module
        # How many times {Refine} calls its module unless told otherwise: the
        # first draft and one repair.
        DEFAULT_ROUNDS = 2

        # @return [#call] the wrapped module
        attr_reader :module

        # @return [Object] the linter
        attr_reader :linter

        # @return [Symbol] the output field linted
        attr_reader :field

        # @return [String] what the repair prompt asks the model to re-emit
        attr_reader :target

        # @return [Integer] how many calls may be made in all, the first included
        attr_reader :max_rounds

        # @param mod [#call] the module to refine
        # @param field [Symbol, String] the output field to lint
        # @param linter [#run, nil] defaults to +Evaluate::Lint::Linter.default+
        # @param target [String, nil] what the repair prompt names; defaults to the field
        # @param max_rounds [Integer] calls in all, the first included
        # @raise [ConfigurationError] when +max_rounds+ is not positive
        def initialize(mod, field:, linter: nil, target: nil, max_rounds: DEFAULT_ROUNDS)
          super()
          unless max_rounds.is_a?(Integer) && max_rounds.positive?
            raise ConfigurationError, "Refine needs at least one round, got #{max_rounds.inspect}"
          end

          @module = mod
          @field = field.to_sym
          @linter = linter || lint::Linter.default
          @target = (target || field).to_s
          @max_rounds = max_rounds
        end

        # Runs the loop.
        #
        # @param inputs [Hash] the input field values
        # @return [Prediction] the best round, with the +refine_*+ fields merged in
        # @raise [StandardError] the first round's error, when it fails
        def forward(**inputs)
          best = nil
          repair = nil
          usage = nil
          rounds = 0
          late_error = nil

          @max_rounds.times do
            rounds += 1
            round_inputs = repair ? inputs.merge(Cosmos::Llm::Predict.accepted_inputs(@module, repair)) : inputs
            begin
              prediction = @module.call(**round_inputs)
            rescue StandardError => e
              raise if best.nil?

              late_error = e.message
              break
            end
            usage = Cosmos::Llm::Usage.add(usage, prediction.usage) if prediction.respond_to?(:usage)
            text = text_of(prediction.fetch(@field))
            findings = @linter.run(text)
            rank = [findings.count(&:p0?), findings.sum(0.0, &:weight)]
            best = [rank, prediction, findings] if best.nil? || (rank <=> best[0]) <= 0
            break if rank[0].zero?

            repair = { FEEDBACK_FIELD => lint.repair_message(findings, @target), DRAFT_FIELD => text }
          end

          finish(best, rounds, usage, late_error)
        end

        private

        def lint
          Cosmos::Llm::Predict.evaluate!::Lint
        end

        def finish(best, rounds, usage, late_error)
          rank, prediction, findings = best
          extra = { refine_rounds: rounds, refine_clean: rank[0].zero?, refine_findings: findings.map(&:to_h) }
          extra[:refine_error] = late_error if late_error
          result = prediction.merge(**extra)
          result.usage = usage if result.respond_to?(:usage=)
          result
        end

        def text_of(value)
          value.is_a?(String) ? value : JSON.generate(value)
        end
      end

      # Loads cosmos-llm-evaluate, which {Refine} and {Critique} need and
      # this gem does not depend on (evaluate depends on predict).
      #
      # @api private
      # @return [::Module] +Cosmos::Llm::Evaluate+
      # @raise [ConfigurationError] when the gem is not installed
      def self.evaluate!
        require 'cosmos/llm/evaluate' unless defined?(Cosmos::Llm::Evaluate::Lint)
        Cosmos::Llm::Evaluate
      rescue LoadError => e
        raise ConfigurationError, "this module needs the cosmos-llm-evaluate gem (#{e.message})"
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
