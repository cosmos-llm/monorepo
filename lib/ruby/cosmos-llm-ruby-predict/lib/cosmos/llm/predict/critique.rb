# frozen_string_literal: true

require 'json'

require_relative 'module'
require_relative 'errors'
require_relative 'refine'

module Cosmos
  module Llm
    module Predict
      # Raised by {Critique#call} when no round shipped and the panel's
      # fallback is +fail+ (the Rust +PredictError::NotConverged+).
      class NotConvergedError < Error
        # @return [Object] the run's +Evaluate::CritiqueReport+
        attr_reader :report

        # @param report [Object] the run's report
        def initialize(report)
          @report = report
          composites = report.rounds.filter_map(&:composite)
          best = composites.empty? ? 'none' : composites.max
          super("the critique did not converge in #{report.rounds.length} round(s) (best composite: #{best})")
        end

        # @return [Integer] how many rounds ran
        def rounds
          report.rounds.length
        end

        # @return [Float, nil] the best composite any round reached
        def best
          report.rounds.filter_map(&:composite).max
        end
      end

      # What a {Critique} run produced: the chosen round's draft (nil when
      # the run failed), every round's draft in order, and the
      # +Evaluate::CritiqueReport+ (rounds, status, chosen round). The Rust
      # +CritiqueResult+.
      CritiqueResult = Data.define(:prediction, :drafts, :report)

      # Runs an author, a judge panel, and revisions until the panel ships a
      # draft or the rounds run out. The Ruby half of the Rust +Critique+
      # (one call per judge). The panel, its decisions and the report are
      # data from cosmos-llm-evaluate (+Evaluate::Panel+), which this gem
      # does not depend on; build the panel with it.
      #
      # Each round:
      #
      # 1. The author runs on the inputs. From round 2 it also gets the
      #    panel's +revision_message+ under {FEEDBACK_FIELD} and its previous
      #    draft under {DRAFT_FIELD}; build its signature with
      #    {Predict.repair_inputs} so it sees them.
      # 2. Every judge runs on the inputs plus {CANDIDATE_FIELD}, +role+,
      #    +rubric+, +dimensions+, +scale+ and +round+ (see
      #    {.judge_signature}), concurrently up to +threads+.
      # 3. Each judge's result is lowered into an +Evaluate::Judgment+: a
      #    prediction through +Judgment.from_values+, or a judgment as is. An
      #    +Evaluate::Judge+ (the LLM-as-judge from 1079) can be seated
      #    directly; it grades the candidate and its judgment takes the seat's
      #    role. A judge that gives no verdict (its call raises, including a
      #    {TruncatedError} or {RefusedError}, its output does not lower, or
      #    it returns a skipped judgment) is left out of the round with a
      #    +judge_failed+ warning, and the composite is re-normalized over the
      #    rest. It is never scored as zero, and never as a pass.
      # 4. The panel closes the round and decides.
      #
      # A failing author ends the run: in round 1 by raising, later with the
      # rounds closed so far, +stopped+ set, and the fallback applied.
      #
      # As a module, {#call} returns the chosen draft with a +critique+ field
      # holding the report and usage summed over every call; a run that
      # fails raises {NotConvergedError}. Score it with
      # +Evaluate::Metrics.critique_composite+ and +critique_no_blockers+.
      #
      # The other way to run a panel is one combined call: a model plays the
      # whole panel in a single tagged reply ({.critique_grammar}), and
      # {.parse_transcript} reads it and re-scores every round on the host
      # (see +critique_transcript.rb+).
      #
      # @example
      #   panel = Cosmos::Llm::Evaluate::Panel.new(judges: [{ 'role' => 'critic', 'weight' => 0.6 },
      #                                                     { 'role' => 'copy', 'weight' => 0.4 }])
      #   judge = Predict.new(Critique.judge_signature)
      #   critique = Critique.new(author, panel: panel, field: :copy, judges: { critic: judge, copy: judge })
      #   result = critique.run(brief: 'a build tool')
      #   result.report.status.type  # => "converged", "fallback" or "failed"
      class Critique < Module
        # The judge input holding the draft under review.
        CANDIDATE_FIELD = :candidate

        # The judge's instructions, as in Rust.
        JUDGE_INSTRUCTIONS = 'You are one judge on a review panel, seated as `role`. Review the candidate against ' \
                             'your rubric. Score it from 0 to `scale`. List under must_fix only problems that must ' \
                             'be fixed before it ships, one per item; leave it empty if there are none. Do not ' \
                             "repeat other judges' points."

        # A signature for a judge module: the draft, the judge's role, rubric,
        # dimensions and scale in; a score, must-fix items, notes and
        # optional per-dimension scores out.
        #
        # @return [Class] a signature class
        def self.judge_signature
          @judge_signature ||= Cosmos::Llm::Signature.build do
            instructions JUDGE_INSTRUCTIONS
            input CANDIDATE_FIELD, String
            input :role, String
            input :rubric, String, required: false, default: ''
            input :dimensions, Array, of: String, required: false, default: []
            input :scale, Float
            output :score, Float
            output :must_fix, Array, of: String
            output :notes, String
            output :dims, Hash, required: false, desc: 'A score per dimension, keyed by name.'
          end
        end

        # @return [#call] the author module
        attr_reader :author

        # @return [Object] the +Evaluate::Panel+
        attr_reader :panel

        # @return [Symbol] the author's output field under review
        attr_reader :field

        # @param author [#call] the module that writes the draft
        # @param panel [Object] an +Evaluate::Panel+ (or its hash)
        # @param field [Symbol, String] the author's output field the judges review
        # @param judges [Hash{String, Symbol => #call}] modules seated by role
        # @param threads [Integer, nil] how many judges run at once; defaults to all
        # @raise [ConfigurationError] when the panel does not validate, or a
        #   judge's role is not on it
        def initialize(author, panel:, field:, judges: {}, threads: nil)
          super()
          evaluate = Cosmos::Llm::Predict.evaluate!
          panel = evaluate::Panel.from_h(panel) if panel.is_a?(Hash)
          begin
            panel.validate!
          rescue evaluate::ConfigurationError => e
            raise ConfigurationError, e.message
          end
          @author = author
          @panel = panel
          @field = field.to_sym
          @threads = threads
          @judges = {}
          judges.each { |role, mod| judge(role, mod) }
        end

        # Seats +mod+ as the judge for +role+.
        #
        # @param role [String, Symbol]
        # @param mod [#call]
        # @return [self]
        # @raise [ConfigurationError] when +role+ is not on the panel or already has a judge
        def judge(role, mod)
          role = role.to_s
          raise ConfigurationError, "role '#{role}' is not on the panel" unless @panel.judge(role)
          raise ConfigurationError, "role '#{role}' already has a judge" if @judges.key?(role)

          @judges[role] = mod
          self
        end

        # @return [Hash{String => #call}] the seated judges, in seating order
        def judges
          @judges.dup
        end

        # Runs the loop.
        #
        # @param inputs [Hash] the author's inputs
        # @return [CritiqueResult]
        # @raise [ConfigurationError] when no seated judge has a positive weight
        # @raise [StandardError] the author's error when its first call fails
        def run(**inputs)
          if @judges.keys.none? { |role| @panel.judge(role).weight.positive? }
            raise ConfigurationError, 'Critique needs a judge for at least one seat with a positive weight'
          end

          state = { rounds: [], drafts: [], usage: nil, stopped: nil, feedback: nil }
          (1..@panel.max_rounds).each do |n|
            break unless round(n, inputs, state)
          end
          conclude(state)
        end

        # Runs the loop and returns the chosen draft.
        #
        # @param inputs [Hash] the author's inputs
        # @return [Prediction] the chosen draft, with +critique+ (the report)
        #   merged in and usage summed over every call
        # @raise [NotConvergedError] when the run failed
        def forward(**inputs)
          result = run(**inputs)
          raise NotConvergedError, result.report if result.prediction.nil?

          result.prediction
        end

        private

        # Runs round +n+; returns whether another round should follow.
        def round(n, inputs, state) # rubocop:disable Naming/MethodParameterName
          feedback = state[:feedback]
          author_inputs = feedback ? inputs.merge(Cosmos::Llm::Predict.accepted_inputs(@author, feedback)) : inputs
          begin
            draft = @author.call(**author_inputs)
          rescue StandardError => e
            raise if n == 1

            state[:stopped] = "the author failed in round #{n}: #{e.message}"
            return false
          end
          state[:usage] = add_usage(state[:usage], draft)
          candidate = text_of(draft.fetch(@field))

          judgments, warnings = judge_round(n, inputs, candidate, state)
          closed = @panel.close_round(n, judgments, warnings: warnings)
          revise = closed.decision == 'revise'
          state[:feedback] = { FEEDBACK_FIELD => @panel.revision_message(closed), DRAFT_FIELD => candidate } if revise
          state[:rounds] << closed
          state[:drafts] << draft
          revise
        end

        def conclude(state)
          report = @panel.conclude(state[:rounds], stopped: state[:stopped])
          prediction = report.chosen && state[:drafts][report.chosen - 1].merge(critique: report)
          prediction.usage = state[:usage] if prediction.respond_to?(:usage=)
          CritiqueResult.new(prediction: prediction, drafts: state[:drafts].freeze, report: report)
        end

        def judge_round(number, inputs, candidate, state)
          replies = run_judges(number, inputs, candidate)
          judgments = []
          warnings = []
          replies.each do |role, reply|
            judgment, usage, failure = lower(role, reply)
            state[:usage] = Cosmos::Llm::Usage.add(state[:usage], usage)
            if failure
              warnings << evaluate::PanelWarning.judge_failed(role, failure)
            else
              judgments << judgment
            end
          end
          [judgments, warnings]
        end

        # Calls every judge, at most +threads+ at a time; replies come back
        # in seating order as [role, result-or-exception].
        def run_judges(number, inputs, candidate)
          jobs = @judges.map do |role, mod|
            spec = @panel.judge(role)
            judge_inputs = inputs.merge(CANDIDATE_FIELD => candidate, role: role, rubric: spec.rubric,
                                        dimensions: spec.dimensions, scale: @panel.scale, round: number)
            [role, mod, judge_inputs]
          end
          slots = [@threads || jobs.length, 1].max
          jobs.each_slice(slots).flat_map do |batch|
            batch.map { |role, mod, judge_inputs| [role, Thread.new { call_judge(mod, judge_inputs) }] }
                 .map { |role, thread| [role, thread.value] }
          end
        end

        def call_judge(mod, judge_inputs)
          if mod.is_a?(evaluate::Judge)
            return mod.grade(answer: judge_inputs[CANDIDATE_FIELD],
                             task: judge_inputs.except(CANDIDATE_FIELD, :role, :rubric, :dimensions, :scale, :round))
          end

          mod.call(**Cosmos::Llm::Predict.accepted_inputs(mod, judge_inputs))
        rescue StandardError => e
          e
        end

        # [judgment, usage, failure reason or nil]
        def lower(role, reply)
          return [nil, reply.respond_to?(:usage) ? reply.usage : nil, reply.message] if reply.is_a?(StandardError)

          usage = reply.respond_to?(:usage) ? reply.usage : nil
          judgment = case reply
                     when evaluate::Score then reply.detail
                     when evaluate::Judgment then reply
                     else evaluate::Judgment.from_values(role, reply.to_h)
                     end
          return [nil, usage, "no verdict (#{judgment.skipped}): #{judgment.notes}"] if judgment.skipped?

          [judgment.role == role ? judgment : judgment.with(role: role), usage, nil]
        rescue evaluate::JudgeError => e
          [nil, usage, e.message]
        end

        def add_usage(total, prediction)
          prediction.respond_to?(:usage) ? Cosmos::Llm::Usage.add(total, prediction.usage) : total
        end

        def text_of(value)
          value.is_a?(String) ? value : JSON.generate(value)
        end

        def evaluate
          Cosmos::Llm::Predict.evaluate!
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
