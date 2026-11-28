# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Evaluate
      # One criterion's verdict from an LLM judge.
      #
      # +verdict+ is one of {VERDICTS}: +passed+, +failed+, or +unassessed+
      # (the judge could not tell, skipped it, or gave a value we do not
      # recognise). +reason+ is the judge's one-line justification.
      #
      # @example
      #   Verdict.new(criterion: 'correct', verdict: 'passed', reason: 'Matches the reference.')
      Verdict = Data.define(:criterion, :verdict, :reason) do
        def initialize(criterion:, verdict:, reason: '')
          super(criterion: criterion.to_s, verdict: Verdict.normalize(verdict), reason: reason.to_s)
        end

        # The words a judge uses for a pass or a fail, mapped to our three.
        # Anything else is +unassessed+.
        #
        # @param value [Object] what the judge wrote
        # @return [String] +passed+, +failed+, or +unassessed+
        def self.normalize(value)
          case value.to_s.strip.downcase
          when 'passed', 'pass', 'true', 'yes', 'met' then 'passed'
          when 'failed', 'fail', 'false', 'no', 'not met', 'unmet' then 'failed'
          else 'unassessed'
          end
        end

        # @param hash [Hash] string or symbol keys
        # @return [Verdict]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          new(criterion: hash['criterion'], verdict: hash['verdict'], reason: hash['reason'] || '')
        end

        # @return [Boolean]
        def passed?
          verdict == 'passed'
        end

        # @return [Boolean]
        def failed?
          verdict == 'failed'
        end

        # @return [Boolean]
        def assessed?
          verdict != 'unassessed'
        end

        # @return [Hash] +criterion+, +verdict+, and +reason+ when there is one
        def to_h
          { 'criterion' => criterion, 'verdict' => verdict, 'reason' => (reason unless reason.empty?) }.compact
        end
      end

      # The possible verdicts, in the order a report lists them.
      VERDICTS = %w[passed failed unassessed].freeze

      # One judge's verdict on one answer.
      #
      # Shares its serialized shape with the Rust +panel::Judgment+ where the
      # two overlap: +role+, +score+, +dims+, +must_fix+, +notes+, with empty
      # fields left out. A Rust panel reads a Ruby judgment (it ignores the
      # extra keys), and {.from_h} reads a Rust one.
      #
      # The Ruby judge adds two fields:
      #
      # - +verdicts+: one {Verdict} per criterion, in criteria order;
      # - +skipped+: nil normally, or why the judge gave no verdict at all
      #   (+truncated+, +refused+). A skipped judgment has no score, not a
      #   zero, as the Rust panel rules require.
      #
      # When built by {Judge}, +score+ is the fraction of assessed criteria
      # that passed times the judge's scale (1.0 unless told otherwise),
      # +dims+ maps each assessed criterion to the scale or 0, and +must_fix+
      # holds one line per failed criterion.
      #
      # @example
      #   judgment = Judgment.from_h('role' => 'critic', 'score' => 9.0, 'must_fix' => ['Cite the benchmark.'])
      #   judgment.score      # => 9.0
      #   judgment.verdicts   # => []
      Judgment = Data.define(:role, :score, :dims, :must_fix, :notes, :verdicts, :skipped) do
        def initialize(role:, score: nil, dims: {}, must_fix: [], notes: '', verdicts: [], skipped: nil)
          verdicts = Array(verdicts).map { |v| v.is_a?(Verdict) ? v : Verdict.from_h(v) }
          super(role: role.to_s, score: score&.to_f, dims: dims.to_h { |k, v| [k.to_s, v.to_f] }.freeze,
                must_fix: Array(must_fix).map(&:to_s).reject { |item| item.strip.empty? }.freeze,
                notes: notes.to_s, verdicts: verdicts.freeze, skipped: skipped&.to_s)
        end

        # Reads the serialized shape, Rust or Ruby.
        #
        # @param hash [Hash] string or symbol keys
        # @return [Judgment]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          new(role: hash.fetch('role'), score: hash['score'], dims: hash['dims'] || {},
              must_fix: hash['must_fix'] || [], notes: hash['notes'] || '', verdicts: hash['verdicts'] || [],
              skipped: hash['skipped'])
        end

        # Lowers a judge's output values into a judgment, as the Rust
        # +Judgment::from_values+ does: +score+ (a number, or a string holding
        # one), +must_fix+ (a list of strings, or one string), +notes+, and
        # +dims+ (an object of numbers). Blank must-fix items are dropped.
        #
        # @param role [String, Symbol] the judge's role
        # @param values [Hash] the judge's output values
        # @return [Judgment]
        # @raise [JudgeError] naming the field whose value has the wrong shape
        def self.from_values(role, values)
          values = values.to_h.transform_keys(&:to_s)
          bad = lambda { |field|
            raise JudgeError, "judge '#{role}' returned an unusable '#{field}': #{values[field].inspect}"
          }
          score = values['score'].nil? ? nil : Judgment.number(values['score']) || bad.call('score')
          must_fix = case values['must_fix']
                     when nil then []
                     when String then [values['must_fix']]
                     when Array then values['must_fix'].each { |item| bad.call('must_fix') unless item.is_a?(String) }
                     else bad.call('must_fix')
                     end
          dims = values['dims'] || {}
          bad.call('dims') unless dims.is_a?(Hash)
          dims = dims.to_h { |name, value| [name, Judgment.number(value) || bad.call('dims')] }
          notes = values['notes']
          notes = JSON.generate(notes) unless notes.nil? || notes.is_a?(String)
          new(role: role, score: score, dims: dims, must_fix: must_fix, notes: notes)
        end

        # A judgment with no verdict, because the judge's reply was cut off or
        # withheld. Every criterion is +unassessed+.
        #
        # @param role [String] the judge's role
        # @param reason [String, Symbol] +truncated+ or +refused+
        # @param criteria [Array<Criterion>] the criteria that went ungraded
        # @param detail [String] what happened, for the verdict reasons
        # @return [Judgment]
        def self.skipped(role, reason, criteria: [], detail: '')
          verdicts = criteria.map { |c| Verdict.new(criterion: c.name, verdict: 'unassessed', reason: detail) }
          new(role: role, verdicts: verdicts, skipped: reason, notes: detail)
        end

        # @api private
        def self.number(value)
          return value.to_f if value.is_a?(Numeric)

          Float(value.to_s.strip, exception: false)
        end

        # @return [Boolean] whether the judge gave no verdict at all
        def skipped?
          !skipped.nil?
        end

        # @return [Array<Verdict>] the verdicts that are +passed+ or +failed+
        def assessed
          verdicts.select(&:assessed?)
        end

        # @return [Array<Verdict>] the +passed+ verdicts
        def passed
          verdicts.select(&:passed?)
        end

        # @return [Array<Verdict>] the +failed+ verdicts
        def failed
          verdicts.select(&:failed?)
        end

        # @return [Array<Verdict>] the +unassessed+ verdicts
        def unassessed
          verdicts.reject(&:assessed?)
        end

        # @param name [String, Symbol] a criterion name
        # @return [Verdict, nil]
        def verdict_for(name)
          verdicts.find { |v| v.criterion == name.to_s }
        end

        # @return [Boolean] whether every criterion was assessed and passed
        def passed?
          !skipped? && !verdicts.empty? && verdicts.all?(&:passed?)
        end

        # @return [Hash] the shared shape; empty fields left out
        def to_h
          {
            'role' => role,
            'score' => score,
            'dims' => (dims unless dims.empty?),
            'must_fix' => (must_fix unless must_fix.empty?),
            'notes' => (notes unless notes.empty?),
            'verdicts' => (verdicts.map(&:to_h) unless verdicts.empty?),
            'skipped' => skipped
          }.compact
        end

        # @return [String] JSON of {#to_h}
        def to_json(*args)
          to_h.to_json(*args)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
