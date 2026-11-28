# frozen_string_literal: true

require 'date'

require_relative 'conformance'

module Cosmos
  module Llm
    module Evaluate
      # The rollout ratchet: when does a model become, or stop being, the
      # default for a module? The Ruby half of the Rust
      # +cosmos_llm_evaluate::ratchet+ module, with the same serde shapes.
      #
      # {.evaluate} is a pure function from daily conformance numbers and a
      # {Policy} to a {Decision}:
      #
      # - **Promote** when every day of the window has data and every day
      #   clears both thresholds: shipped rate (default 0.90) and clean-parse
      #   rate (default 0.95).
      # - **Demote** when any day's shipped rate falls below the *demote
      #   floor*, half the shipped threshold by default. The floor sits well
      #   below the promote bar, so one noisy day just under the bar holds
      #   rather than bounces.
      # - **Hold** otherwise, always with a {HoldReason}: a missing day
      #   (named), a day below the bar (named), bad input, or a bad policy.
      #
      # Days are run-weighted: two rows on one date, say from two devsets,
      # add their runs, so a day is one rate over all of its runs.
      #
      # @example
      #   policy = Ratchet::Policy.new(window_days: 3)
      #   stats = %w[2026-11-25 2026-11-26 2026-11-27].map do |d|
      #     Ratchet::DailyStat.new(date: d, runs: 20, shipped: 19, clean: 20)
      #   end
      #   Ratchet.evaluate(stats, policy, '2026-11-27').to_h  # => { "decision" => "promote", "evidence_days" => 3 }
      module Ratchet
        # A strict +YYYY-MM-DD+ date.
        DATE = /\A\d{4}-\d{2}-\d{2}\z/.freeze
        private_constant :DATE

        # Days since the civil epoch for a strict +YYYY-MM-DD+ date, or nil.
        #
        # @api private
        def self.day_of(text)
          text = text.to_s
          return nil unless DATE.match?(text)

          y, m, d = text.split('-').map(&:to_i)
          Date.valid_date?(y, m, d) ? Date.new(y, m, d).jd : nil
        end

        # @api private
        def self.date_of(day)
          Date.jd(day).strftime('%Y-%m-%d')
        end

        # One day of conformance numbers, as counts; the Rust +DailyStat+.
        DailyStat = Data.define(:date, :runs, :shipped, :clean) do
          def initialize(date:, runs:, shipped:, clean:)
            super(date: date.to_s, runs: Integer(runs), shipped: Integer(shipped), clean: Integer(clean))
          end

          # The counts of +report+, dated +date+.
          #
          # @param date [String] +YYYY-MM-DD+
          # @param report [Conformance::Report]
          # @return [DailyStat]
          def self.from_report(date, report)
            new(date: date, runs: report.runs, shipped: report.shipped, clean: report.clean)
          end

          # @param hash [Hash]
          # @return [DailyStat]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(date: h.fetch('date'), runs: h.fetch('runs'), shipped: h.fetch('shipped'), clean: h.fetch('clean'))
          end

          # @api private
          # @return [String, nil] what is wrong with the row
          def problem
            return "'#{date}' is not a YYYY-MM-DD date" unless Ratchet.day_of(date)
            return "#{date} has no runs" unless runs.positive?
            if shipped > runs || clean > runs || shipped.negative? || clean.negative?
              return "#{date} counts more shipped (#{shipped}) or clean (#{clean}) runs than runs (#{runs})"
            end

            nil
          end

          # @return [Hash] the serde shape
          def to_h
            { 'date' => date, 'runs' => runs, 'shipped' => shipped, 'clean' => clean }
          end
        end

        # The thresholds; the Rust +RatchetPolicy+. Missing fields take the
        # defaults when read.
        Policy = Data.define(:window_days, :shipped_threshold, :clean_parse_threshold, :demote_ratio) do
          def initialize(window_days: 14, shipped_threshold: 0.90, clean_parse_threshold: 0.95, demote_ratio: 0.5)
            super(window_days: Integer(window_days), shipped_threshold: Float(shipped_threshold),
                  clean_parse_threshold: Float(clean_parse_threshold), demote_ratio: Float(demote_ratio))
          end

          # @param hash [Hash]
          # @return [Policy]
          def self.from_h(hash)
            new(**hash.transform_keys(&:to_sym).slice(*members))
          end

          # @return [Float] the shipped rate under which a day demotes
          def demote_floor
            shipped_threshold * demote_ratio
          end

          # @api private
          # @return [String, nil] what is wrong with the policy
          def problem
            unit = ->(x) { x.finite? && x.between?(0.0, 1.0) }
            if window_days < 1 then 'window_days must be at least 1'
            elsif !unit.call(shipped_threshold) then "shipped_threshold #{shipped_threshold} is outside 0..=1"
            elsif !unit.call(clean_parse_threshold)
              "clean_parse_threshold #{clean_parse_threshold} is outside 0..=1"
            elsif !unit.call(demote_ratio) then "demote_ratio #{demote_ratio} is outside 0..=1"
            end
          end

          # @return [Hash] the serde shape
          def to_h
            { 'window_days' => window_days, 'shipped_threshold' => shipped_threshold,
              'clean_parse_threshold' => clean_parse_threshold, 'demote_ratio' => demote_ratio }
          end
        end

        # Why the ratchet held; the Rust +HoldReason+, tagged by +kind+:
        # +invalid_policy+ (+detail+), +invalid_today+ (+today+),
        # +invalid_stats+ (+problems+), +missing_days+ and +below_threshold+
        # (+dates+, oldest first).
        # Each {HoldReason} kind and the serde field holding its detail.
        HOLD_FIELDS = { invalid_policy: 'detail', invalid_today: 'today', invalid_stats: 'problems',
                        missing_days: 'dates', below_threshold: 'dates' }.freeze

        HoldReason = Data.define(:kind, :detail) do
          def initialize(kind:, detail:)
            kind = Conformance.enum(kind, HOLD_FIELDS.keys, 'hold reason')
            detail = %i[invalid_policy invalid_today].include?(kind) ? detail.to_s : Array(detail).map(&:to_s)
            super(kind: kind, detail: detail.freeze)
          end

          # @param hash [Hash]
          # @return [HoldReason]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            kind = h.fetch('kind').to_sym
            field = HOLD_FIELDS.fetch(kind) { raise ConfigurationError, "unknown hold reason #{kind}" }
            new(kind: kind, detail: h[field])
          end

          # @return [Hash] the serde shape
          def to_h
            { 'kind' => kind.to_s, HOLD_FIELDS.fetch(kind) => detail }
          end

          # @return [String] the Rust +Display+ text
          def to_s
            case kind
            when :invalid_policy then "invalid policy: #{detail}"
            when :invalid_today then "'#{detail}' is not a YYYY-MM-DD date"
            when :invalid_stats then "invalid stats: #{detail.join('; ')}"
            when :missing_days then "no data for #{detail.join(', ')}"
            else "below threshold on #{detail.join(', ')}"
            end
          end
        end

        # The ratchet's answer, the Rust +RatchetDecision+: a recommendation,
        # not an action. Whoever owns the module's default model acts on it.
        #
        # - +promote+: +evidence_days+ passed.
        # - +hold+: +reason+, with +passing_days+ and +observed_days+.
        # - +demote+: the earliest +date+ under the floor, its
        #   +shipped_rate+, and the +floor+.
        Decision = Data.define(:decision, :evidence_days, :reason, :passing_days, :observed_days, :date,
                               :shipped_rate, :floor) do
          def initialize(decision:, evidence_days: nil, reason: nil, passing_days: nil, observed_days: nil,
                         date: nil, shipped_rate: nil, floor: nil)
            decision = Conformance.enum(decision, %i[promote hold demote], 'ratchet decision')
            reason = HoldReason.from_h(reason) if reason.is_a?(Hash)
            int = ->(x) { x.nil? ? nil : Integer(x) }
            float = ->(x) { x.nil? ? nil : Float(x) }
            super(decision: decision, evidence_days: int.call(evidence_days), reason: reason,
                  passing_days: int.call(passing_days), observed_days: int.call(observed_days), date: date&.to_s,
                  shipped_rate: float.call(shipped_rate), floor: float.call(floor))
          end

          # @return [Decision]
          def self.promote(evidence_days)
            new(decision: :promote, evidence_days: evidence_days)
          end

          # @return [Decision]
          def self.hold(reason, passing_days, observed_days)
            new(decision: :hold, reason: reason, passing_days: passing_days, observed_days: observed_days)
          end

          # @return [Decision]
          def self.demote(date, shipped_rate, floor)
            new(decision: :demote, date: date, shipped_rate: shipped_rate, floor: floor)
          end

          # @param hash [Hash]
          # @return [Decision]
          def self.from_h(hash)
            new(**hash.transform_keys(&:to_sym).slice(*members))
          end

          # @return [Boolean]
          def promote?
            decision == :promote
          end

          # @return [Boolean]
          def hold?
            decision == :hold
          end

          # @return [Boolean]
          def demote?
            decision == :demote
          end

          # @return [Hash] the serde shape
          def to_h
            case decision
            when :promote then { 'decision' => 'promote', 'evidence_days' => evidence_days }
            when :hold
              { 'decision' => 'hold', 'reason' => reason.to_h, 'passing_days' => passing_days,
                'observed_days' => observed_days }
            else { 'decision' => 'demote', 'date' => date, 'shipped_rate' => shipped_rate, 'floor' => floor }
            end
          end
        end

        # Decides from +stats+ for the +policy.window_days+ days ending on
        # +today+ (+YYYY-MM-DD+). Rows dated outside the window are ignored;
        # rows that are not well-formed (bad date, no runs, counts over runs)
        # are left out of every rate.
        #
        # The checks run in this order: a bad policy or +today+ holds; a day
        # under the demote floor demotes; a bad row holds; a missing day
        # holds; a day under either threshold holds; otherwise the ratchet
        # promotes. Demote comes before the data checks so a gap in the data
        # cannot hide a breakage.
        #
        # @param stats [Array<DailyStat, Hash>]
        # @param policy [Policy, Hash]
        # @param today [String] +YYYY-MM-DD+
        # @return [Decision]
        def self.evaluate(stats, policy, today)
          policy = Policy.from_h(policy) if policy.is_a?(Hash)
          if (detail = policy.problem)
            return Decision.hold(HoldReason.new(kind: :invalid_policy, detail: detail), 0, 0)
          end

          finish = day_of(today)
          return Decision.hold(HoldReason.new(kind: :invalid_today, detail: today.to_s), 0, 0) unless finish

          start = finish - policy.window_days + 1
          problems, days = aggregate(stats, start, finish)

          floor = policy.demote_floor
          passing = 0
          below = []
          days.sort.each do |day, (runs, shipped, clean)|
            shipped_rate = shipped.to_f / runs
            clean_rate = clean.to_f / runs
            return Decision.demote(date_of(day), shipped_rate, floor) if shipped_rate < floor

            if shipped_rate >= policy.shipped_threshold && clean_rate >= policy.clean_parse_threshold
              passing += 1
            else
              below << date_of(day)
            end
          end
          observed = days.length

          hold = ->(kind, detail) { Decision.hold(HoldReason.new(kind: kind, detail: detail), passing, observed) }
          return hold.call(:invalid_stats, problems) unless problems.empty?

          missing = (start..finish).reject { |d| days.key?(d) }.map { |d| date_of(d) }
          return hold.call(:missing_days, missing) unless missing.empty?
          return hold.call(:below_threshold, below) unless below.empty?

          Decision.promote(passing)
        end

        # @api private
        def self.aggregate(stats, start, finish)
          problems = []
          days = Hash.new { |h, k| h[k] = [0, 0, 0] }
          stats.each do |stat|
            stat = DailyStat.from_h(stat) if stat.is_a?(Hash)
            if (problem = stat.problem)
              problems << problem
              next
            end
            day = day_of(stat.date)
            next if day < start || day > finish

            agg = days[day]
            agg[0] += stat.runs
            agg[1] += stat.shipped
            agg[2] += stat.clean
          end
          [problems, days.to_h]
        end
      end
    end
  end
end
