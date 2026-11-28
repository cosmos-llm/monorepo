# frozen_string_literal: true

require 'json'

require_relative 'errors'
require_relative 'judgment'

module Cosmos
  module Llm
    module Evaluate
      # One seat on a {Panel}: a role, the share of the composite its score
      # carries (0 means heard but not scored), the dimensions it should
      # report, and the rubric it is shown. The Rust +panel::JudgeSpec+.
      JudgeSpec = Data.define(:role, :weight, :dimensions, :rubric) do
        def initialize(role:, weight:, dimensions: [], rubric: '')
          super(role: role.to_s, weight: Float(weight), dimensions: Array(dimensions).map(&:to_s).freeze,
                rubric: rubric.to_s)
        end

        # @param hash [Hash] the serde shape
        # @return [JudgeSpec]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(role: h.fetch('role'), weight: h.fetch('weight'), dimensions: h['dimensions'] || [],
              rubric: h['rubric'] || '')
        end

        # @return [Hash] the serde shape; empty fields left out
        def to_h
          hash = { 'role' => role, 'weight' => weight }
          hash['dimensions'] = dimensions.dup unless dimensions.empty?
          hash['rubric'] = rubric unless rubric.empty?
          hash
        end
      end

      # Something a panel noticed that does not stop the run. The Rust
      # +PanelWarning+, tagged by +type+:
      #
      # - +weak_debate+ (+role+, +copies+): a judge's must-fix items all
      #   repeat another judge's;
      # - +judge_failed+ (+role+, +reason+): the judge gave no verdict (its
      #   call failed, was cut off, or was refused) and was left out;
      # - +unknown_role+ (+role+), +duplicate_role+ (+role+);
      # - +score_clamped+ (+role+, +given+);
      # - +composite_mismatch+ (+round+, +claimed+, +actual+);
      # - +round_not_open+ (+round+).
      PanelWarning = Data.define(:type, :fields) do
        def initialize(type:, fields: {})
          super(type: type.to_s, fields: fields.to_h.transform_keys(&:to_s).freeze)
        end

        # @param hash [Hash] the serde shape
        # @return [PanelWarning]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(type: h.fetch('type'), fields: h.except('type'))
        end

        # @return [PanelWarning]
        def self.weak_debate(role, copies)
          new(type: 'weak_debate', fields: { role: role, copies: copies })
        end

        # @return [PanelWarning]
        def self.judge_failed(role, reason)
          new(type: 'judge_failed', fields: { role: role, reason: reason.to_s })
        end

        # @return [PanelWarning]
        def self.unknown_role(role)
          new(type: 'unknown_role', fields: { role: role })
        end

        # @return [PanelWarning]
        def self.duplicate_role(role)
          new(type: 'duplicate_role', fields: { role: role })
        end

        # @return [PanelWarning]
        def self.score_clamped(role, given)
          new(type: 'score_clamped', fields: { role: role, given: given })
        end

        # @return [PanelWarning]
        def self.composite_mismatch(round, claimed, actual)
          new(type: 'composite_mismatch', fields: { round: round, claimed: claimed, actual: actual })
        end

        # @return [PanelWarning]
        def self.round_not_open(round)
          new(type: 'round_not_open', fields: { round: round })
        end

        # @param key [String, Symbol]
        # @return [Object, nil] a field of the warning
        def [](key)
          fields[key.to_s]
        end

        # @return [Hash] the serde shape: +type+ and the fields; a nil
        #   +actual+ is left out
        def to_h
          { 'type' => type }.merge(fields.compact)
        end
      end

      # One closed round of a critique: the judgments that counted, in panel
      # order, the host's composite (nil when no weighted judge scored), the
      # distinct must-fix items, the decision (+ship+, +revise+, +stop+) and
      # what the host noticed. The Rust +panel::Round+.
      Round = Data.define(:n, :judgments, :composite, :must_fix_count, :decision, :warnings) do
        def initialize(n:, decision:, judgments: [], composite: nil, must_fix_count: 0, warnings: []) # rubocop:disable Naming/MethodParameterName
          super(n: Integer(n), judgments: judgments.map { |j| j.is_a?(Judgment) ? j : Judgment.from_h(j) }.freeze,
                composite: composite&.to_f, must_fix_count: Integer(must_fix_count), decision: decision.to_s,
                warnings: warnings.map { |w| w.is_a?(PanelWarning) ? w : PanelWarning.from_h(w) }.freeze)
        end

        # @param hash [Hash] the serde shape
        # @return [Round]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(n: h.fetch('n'), judgments: h['judgments'] || [], composite: h['composite'],
              must_fix_count: h.fetch('must_fix_count'), decision: h.fetch('decision'), warnings: h['warnings'] || [])
        end

        # @return [Boolean]
        def ship?
          decision == 'ship'
        end

        # @return [Hash] the serde shape
        def to_h
          hash = { 'n' => n, 'judgments' => judgments.map(&:to_h) }
          hash['composite'] = composite unless composite.nil?
          hash.merge!('must_fix_count' => must_fix_count, 'decision' => decision)
          hash['warnings'] = warnings.map(&:to_h) unless warnings.empty?
          hash
        end
      end

      # How a critique run ended: +converged+, +fallback+ (with +kind+
      # +ship_best+ or +ship_last+), or +failed+. The Rust +CritiqueStatus+.
      CritiqueStatus = Data.define(:type, :kind) do
        def initialize(type:, kind: nil)
          super(type: type.to_s, kind: kind&.to_s)
        end

        # @param hash [Hash] the serde shape
        # @return [CritiqueStatus]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(type: h.fetch('type'), kind: h['kind'])
        end

        # @return [Hash] the serde shape
        def to_h
          { 'type' => type, 'kind' => kind }.compact
        end
      end

      # The record of a whole critique run: every closed round, how it
      # ended, the round whose draft is returned (nil when the run failed),
      # the panel's scale, and why it stopped early, if it did. The Rust
      # +panel::CritiqueReport+.
      CritiqueReport = Data.define(:v, :rounds, :status, :chosen, :scale, :stopped) do
        def initialize(rounds:, status:, scale:, v: Panel::VERSION, chosen: nil, stopped: nil) # rubocop:disable Naming/MethodParameterName
          super(v: Integer(v), rounds: rounds.map { |r| r.is_a?(Round) ? r : Round.from_h(r) }.freeze,
                status: status.is_a?(CritiqueStatus) ? status : CritiqueStatus.from_h(status),
                chosen: chosen && Integer(chosen), scale: Float(scale), stopped: stopped&.to_s)
        end

        # @param hash [Hash] the serde shape
        # @return [CritiqueReport]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(v: h.fetch('v'), rounds: h.fetch('rounds'), status: h.fetch('status'), chosen: h['chosen'],
              scale: h.fetch('scale'), stopped: h['stopped'])
        end

        # @return [Round, nil] the chosen round
        def chosen_round
          chosen && rounds.find { |r| r.n == chosen }
        end

        # @return [Float, nil] the chosen round's composite
        def composite
          chosen_round&.composite
        end

        # @return [Integer, nil] the chosen round's must-fix count, nil when
        #   nothing was chosen
        def must_fix_count
          chosen_round&.must_fix_count
        end

        # @return [Array<PanelWarning>] every warning, from every round
        def warnings
          rounds.flat_map(&:warnings)
        end

        # @return [Hash] the serde shape
        def to_h
          hash = { 'v' => v, 'rounds' => rounds.map(&:to_h), 'status' => status.to_h }
          hash['chosen'] = chosen unless chosen.nil?
          hash['scale'] = scale
          hash['stopped'] = stopped unless stopped.nil?
          hash
        end

        # @return [String]
        def to_json(*args)
          to_h.to_json(*args)
        end
      end

      # A weighted judge panel that decides whether a draft ships. The Ruby
      # half of the Rust +cosmos_llm_evaluate::panel+: the same IRs, serde
      # shapes and rules, so a panel file or a {CritiqueReport} reads the
      # same in both.
      #
      # Each round several judges score a draft and list blocking problems,
      # the host combines their scores, and the draft ships only when the
      # composite clears the threshold *and* nothing blocking is left.
      # Otherwise the must-fix items go back to the author, up to
      # +max_rounds+, after which +fallback+ (+ship_best+, +ship_last+,
      # +fail+) picks what to return.
      #
      # Everything here is data and pure functions; the loop that calls an
      # author and judges is +Predict::Critique+. The judgments are the
      # {Judgment} IR the LLM judge ({Judge}) already returns.
      #
      # ## Rules the host enforces
      #
      # - Missing judges do not drag the score down: the composite is
      #   re-normalized over the judges that actually scored. A judge whose
      #   call was cut off, refused, or failed has no score, not a zero.
      # - Weight 0 is heard but does not score. The author can sit on the
      #   panel; its notes and must-fix items count, its score does not.
      # - Self-reported totals are never trusted: {#check_claim} re-checks a
      #   composite a model claims.
      # - Copied criticism is flagged as +weak_debate+.
      #
      # @example
      #   panel = Panel.new(judges: [JudgeSpec.new(role: 'author', weight: 0),
      #                              JudgeSpec.new(role: 'critic', weight: 0.6),
      #                              JudgeSpec.new(role: 'copy', weight: 0.4)])
      #   round = panel.close_round(1, [Judgment.new(role: 'critic', score: 9.0, must_fix: ['Cite the benchmark.']),
      #                                 Judgment.new(role: 'copy', score: 8.0)])
      #   round.composite   # => 8.6
      #   round.decision    # => "revise" (a blocker outranks a good score)
      Panel = Data.define(:v, :judges, :threshold, :scale, :max_rounds, :fallback) do
        def initialize(judges:, v: Panel::VERSION, threshold: Panel::DEFAULT_THRESHOLD, scale: Panel::DEFAULT_SCALE, # rubocop:disable Naming/MethodParameterName
                       max_rounds: Panel::DEFAULT_MAX_ROUNDS, fallback: 'ship_best')
          super(v: Integer(v), judges: judges.map { |j| j.is_a?(JudgeSpec) ? j : JudgeSpec.from_h(j) }.freeze,
                threshold: Float(threshold), scale: Float(scale), max_rounds: Integer(max_rounds),
                fallback: fallback.to_s)
        end

        # @param hash [Hash] the serde shape; missing settings take the defaults
        # @return [Panel]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_sym)
          new(**h.slice(:v, :judges, :threshold, :scale, :max_rounds, :fallback))
        end

        # @param text [String] JSON
        # @return [Panel]
        def self.from_json(text)
          from_h(JSON.parse(text))
        end

        # Lowercases and collapses whitespace, for comparing must-fix items.
        #
        # @param item [String]
        # @return [String]
        def self.normalize_item(item)
          item.to_s.split.join(' ').downcase
        end

        # @return [Hash] the serde shape
        def to_h
          { 'v' => v, 'judges' => judges.map(&:to_h), 'threshold' => threshold, 'scale' => scale,
            'max_rounds' => max_rounds, 'fallback' => fallback }
        end

        # @return [String]
        def to_json(*args)
          to_h.to_json(*args)
        end

        # Checks the panel is usable.
        #
        # @return [self]
        # @raise [ConfigurationError] for a newer version, no judges, a
        #   duplicate role, a negative or non-finite weight, no positive
        #   weight, a scale that is not positive, a threshold outside
        #   +0..scale+, zero rounds, or an unknown fallback
        def validate!
          fail_with = ->(message) { raise ConfigurationError, message }
          fail_with.call("panel version #{v} is newer than this gem reads (#{Panel::VERSION})") if v > Panel::VERSION
          fail_with.call('a panel needs at least one judge') if judges.empty?
          seen = {}
          judges.each do |judge|
            fail_with.call("panel role '#{judge.role}' appears twice") if seen[judge.role]
            seen[judge.role] = true
            unless judge.weight.finite? && judge.weight >= 0
              fail_with.call("judge '#{judge.role}' has weight #{judge.weight}; weights must be finite and " \
                             'non-negative')
            end
          end
          if judges.none? { |j| j.weight.positive? }
            fail_with.call('a panel needs at least one judge with a positive weight')
          end
          fail_with.call("panel scale must be positive, got #{scale}") unless scale.finite? && scale.positive?
          fail_with.call("panel threshold #{threshold} is outside 0..=#{scale}") unless threshold.between?(0, scale)
          fail_with.call('a panel needs at least one round') unless max_rounds.positive?
          fail_with.call("unknown panel fallback #{fallback.inspect}") unless Panel::FALLBACKS.include?(fallback)
          self
        end

        # @param role [String, Symbol]
        # @return [JudgeSpec, nil] the judge seated as +role+
        def judge(role)
          judges.find { |j| j.role == role.to_s }
        end

        # The weight each scoring judge carries once missing judges are
        # removed: the panel weights of judges with a positive weight and a
        # finite score, re-normalized to sum to 1. Empty when none scored.
        # Judgments from roles not on the panel are ignored, and only the
        # first judgment from a role counts.
        #
        # @param judgments [Array<Judgment>]
        # @return [Array<Array(String, Float)>] role and weight pairs
        def effective_weights(judgments)
          scored = judgments.uniq(&:role).filter_map do |j|
            next unless j.score&.finite?

            weight = judge(j.role)&.weight
            [j.role, weight] if weight&.positive?
          end
          total = scored.sum(0.0) { |_, w| w }
          scored.map { |role, w| [role, w / total] }
        end

        # The weighted mean of the scores given, over {#effective_weights},
        # rounded to four decimals. Nil when no judge with a positive weight
        # scored.
        #
        # @param judgments [Array<Judgment>]
        # @return [Float, nil]
        def composite(judgments)
          weights = effective_weights(judgments)
          return nil if weights.empty?

          sum = weights.sum(0.0) { |role, w| judgments.find { |j| j.role == role }.score * w }
          (sum * 10_000.0).round / 10_000.0
        end

        # Distinct must-fix items, after {.normalize_item}, from judges on the
        # panel. Weight does not matter: a blocker from a weight-0 seat still
        # blocks.
        #
        # @param judgments [Array<Judgment>]
        # @return [Integer]
        def must_fix_count(judgments)
          items = judgments.select { |j| judge(j.role) }.flat_map(&:must_fix)
          items.map { |item| Panel.normalize_item(item) }.uniq.length
        end

        # Ship when +composite >= threshold+ and nothing blocks; otherwise
        # revise, or stop once round +n+ is the last.
        #
        # @param n [Integer] the round
        # @param composite [Float, nil]
        # @param must_fix_count [Integer]
        # @return [String] +ship+, +revise+ or +stop+
        def decide(n, composite, must_fix_count) # rubocop:disable Naming/MethodParameterName
          if composite && composite >= threshold && must_fix_count.zero?
            'ship'
          elsif n >= max_rounds
            'stop'
          else
            'revise'
          end
        end

        # Weak-debate warnings: a judge whose must-fix items are all among
        # another judge's. Two identical lists warn once, against the earlier
        # judge.
        #
        # @param judgments [Array<Judgment>]
        # @return [Array<PanelWarning>]
        def weak_debate(judgments)
          sets = judgments.map { |j| [j.role, j.must_fix.map { |item| Panel.normalize_item(item) }.uniq.sort] }
          sets.each_with_index.filter_map do |(role, items), i|
            next if items.empty?

            copied = sets.each_with_index.find do |(_, other), k|
              k != i && (items - other).empty? && (items != other || k < i)
            end
            PanelWarning.weak_debate(role, copied[0][0]) if copied
          end
        end

        # Closes round +n+: drops judgments from unknown or repeated roles,
        # clamps scores into +0..scale+ (a non-finite score is dropped),
        # orders judgments as the panel does, computes the composite and
        # must-fix count, decides, and runs the weak-debate check. +warnings+
        # gathered while the round ran (e.g. +judge_failed+) come first.
        #
        # @param n [Integer] the round, from 1
        # @param judgments [Array<Judgment, Hash>]
        # @param warnings [Array<PanelWarning>]
        # @return [Round]
        def close_round(n, judgments, warnings: []) # rubocop:disable Naming/MethodParameterName
          warnings = warnings.dup
          kept = []
          judgments.each do |judgment|
            judgment = Judgment.from_h(judgment) unless judgment.is_a?(Judgment)
            if judge(judgment.role).nil?
              warnings << PanelWarning.unknown_role(judgment.role)
            elsif kept.any? { |k| k.role == judgment.role }
              warnings << PanelWarning.duplicate_role(judgment.role)
            else
              kept << clamp(judgment, warnings)
            end
          end
          kept = kept.sort_by { |j| judges.index { |s| s.role == j.role } }
          warnings.concat(weak_debate(kept))
          score = composite(kept)
          count = must_fix_count(kept)
          Round.new(n: n, judgments: kept, composite: score, must_fix_count: count, decision: decide(n, score, count),
                    warnings: warnings)
        end

        # A +composite_mismatch+ warning when +claimed+ is more than
        # {MISMATCH_TOLERANCE} from the round's composite, else nil.
        #
        # @param round [Round]
        # @param claimed [Float]
        # @return [PanelWarning, nil]
        def check_claim(round, claimed)
          off = round.composite.nil? || (round.composite - claimed).abs > Panel::MISMATCH_TOLERANCE
          PanelWarning.composite_mismatch(round.n, claimed, round.composite) if off
        end

        # The round the fallback returns when none shipped, by number:
        # +ship_best+ takes the highest composite, the later round on a tie,
        # with unscored rounds ranked last; +ship_last+ takes the last round;
        # +fail+ takes none.
        #
        # @param rounds [Array<Round>]
        # @return [Integer, nil]
        def select_fallback(rounds)
          case fallback
          when 'ship_last' then rounds.last&.n
          when 'ship_best'
            rank = ->(r) { r.composite.nil? ? [0, 0.0] : [1, r.composite] }
            rounds.reduce(nil) { |best, r| best && (rank.call(best) <=> rank.call(r)) == 1 ? best : r }&.n
          end
        end

        # The report for a run that closed +rounds+: converged on the first
        # round that shipped, otherwise whatever the fallback picks.
        #
        # @param rounds [Array<Round>]
        # @param stopped [String, nil] why the run stopped early
        # @return [CritiqueReport]
        def conclude(rounds, stopped: nil)
          shipped = rounds.find(&:ship?)&.n
          status, chosen = if shipped
                             [CritiqueStatus.new(type: 'converged'), shipped]
                           elsif (n = select_fallback(rounds))
                             [CritiqueStatus.new(type: 'fallback', kind: fallback), n]
                           else
                             [CritiqueStatus.new(type: 'failed'), nil]
                           end
          CritiqueReport.new(rounds: rounds, status: status, chosen: chosen, scale: scale, stopped: stopped)
        end

        # The note sent back to the author after a round that did not ship:
        # the composite against the threshold, every must-fix item by judge,
        # then the other notes, in the same words as Rust's
        # +revision_message+. Ends by asking for the revised draft alone.
        #
        # @param round [Round]
        # @return [String]
        def revision_message(round)
          score = round.composite.nil? ? 'no score' : Panel.number(round.composite)
          lines = ["<critique round=\"#{round.n}\">",
                   "Round #{round.n} scored #{score} against a threshold of #{Panel.number(threshold)} " \
                   "(scale #{Panel.number(scale)}), with #{round.must_fix_count} blocking item(s)."]
          blockers = round.judgments.flat_map { |j| j.must_fix.map { |item| "- [#{j.role}] #{item}" } }
          lines.push('', 'Must fix:', *blockers) unless blockers.empty?
          notes = round.judgments.reject { |j| j.notes.strip.empty? }.map { |j| "- [#{j.role}] #{j.notes.strip}" }
          lines.push('', 'Notes:', *notes) unless notes.empty?
          lines.push('', 'Revise the draft to fix every must-fix item and reply with the revised draft only.',
                     '</critique>')
          lines.join("\n")
        end

        # Formats a number as Rust's +Display+ does: +8+ for 8.0, +8.6+ for 8.6.
        #
        # @api private
        def self.number(value)
          value == value.to_i ? value.to_i.to_s : value.to_s
        end

        private

        def clamp(judgment, warnings)
          score = judgment.score
          return judgment if score.nil?
          return judgment.with(score: nil) unless score.finite?
          return judgment if score.between?(0, scale)

          warnings << PanelWarning.score_clamped(judgment.role, score)
          judgment.with(score: score.clamp(0.0, scale))
        end
      end

      # The panel format version this gem reads and writes.
      Panel::VERSION = 1

      # The composite a draft needs to ship unless told otherwise.
      Panel::DEFAULT_THRESHOLD = 8.0

      # The top of the scoring scale unless told otherwise.
      Panel::DEFAULT_SCALE = 10.0

      # How many rounds a panel runs unless told otherwise.
      Panel::DEFAULT_MAX_ROUNDS = 3

      # How far a claimed composite may be from the host's before it is a
      # mismatch.
      Panel::MISMATCH_TOLERANCE = 0.01

      # What to return when no round converged.
      Panel::FALLBACKS = %w[ship_best ship_last fail].freeze
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
