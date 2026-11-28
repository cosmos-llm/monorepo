# frozen_string_literal: true

require_relative 'errors'

module Cosmos
  module Llm
    module Evaluate
      # Protocol conformance: does a model follow the output protocol a module
      # depends on? The Ruby half of the Rust
      # +cosmos_llm_evaluate::conformance+ module, with the same serde shapes.
      #
      # Task metrics ask whether an answer is right. Conformance asks whether
      # the reply was well-formed enough to use at all: parsed with no
      # warnings, with every required part present. A model that gets the
      # answer right in a malformed reply still breaks the program that reads
      # it.
      #
      # This module is the pure half. A runner (+Predict::Conformance+ in
      # cosmos-llm-predict) calls the model, drains its whole reply through
      # the parser, and records what it saw as an {Observation}. {.classify}
      # turns that into an {Outcome} by ordered rules, and a {Report} collects
      # one {Row} per example with its rates. A {Ratchet::DailyStat} built
      # from reports feeds the {Ratchet}.
      #
      # @example
      #   seen = Conformance::Observation.complete.with_warning('duplicate <SHIP> skipped at byte 912')
      #   Conformance.classify(seen).reason              # => "warning"
      #   Conformance.classify(Conformance::Observation.complete).shipped?  # => true
      module Conformance
        # The report version this gem reads and writes.
        REPORT_VERSION = 1

        # How far a reply got: +absent+, +incomplete+ (with what was
        # missing), or +complete+. The Rust +ResultState+.
        STATES = %i[absent incomplete complete].freeze

        # Why a reply was usable only in part. The Rust +DegradedReason+.
        DEGRADED_REASONS = %i[parse_error warning incomplete_result].freeze

        # Why a reply was not usable. The Rust +FailedReason+.
        FAILED_REASONS = %i[error no_result].freeze

        # Every outcome status.
        STATUSES = %i[shipped degraded failed].freeze

        # @api private
        def self.enum(value, allowed, what)
          sym = value.to_s.to_sym
          return sym if allowed.include?(sym)

          raise ConfigurationError, "unknown #{what} #{value.inspect} (expected one of #{allowed.join(', ')})"
        end

        # How far a reply got towards a usable result; the Rust
        # +ResultState+, serde shape +{"state": "incomplete", "missing": [...]}+.
        ResultState = Data.define(:state, :missing) do
          def initialize(state: :absent, missing: [])
            state = Conformance.enum(state, STATES, 'result state')
            super(state: state, missing: state == :incomplete ? Array(missing).map(&:to_s).freeze : [].freeze)
          end

          # @return [ResultState]
          def self.absent
            new(state: :absent)
          end

          # @return [ResultState]
          def self.complete
            new(state: :complete)
          end

          # @param missing [Array<String>] what never closed
          # @return [ResultState]
          def self.incomplete(missing)
            new(state: :incomplete, missing: missing)
          end

          # @param hash [Hash, nil]
          # @return [ResultState]
          def self.from_h(hash)
            return absent if hash.nil?

            h = hash.transform_keys(&:to_s)
            new(state: h.fetch('state'), missing: h['missing'] || [])
          end

          # @return [Hash] the serde shape
          def to_h
            state == :incomplete ? { 'state' => 'incomplete', 'missing' => missing } : { 'state' => state.to_s }
          end
        end

        # What a runner saw while draining one reply through the parser; the
        # Rust +Observation+.
        #
        # Record everything: the whole stream is drained before deciding, so
        # a warning that comes after the result still counts.
        #
        # @!attribute [r] parse_error
        #   @return [String, nil] the parser's error, when the reply broke the
        #     protocol's structure
        # @!attribute [r] error
        #   @return [String, nil] any other error: the call failed, or the runner did
        # @!attribute [r] warnings
        #   @return [Array<String>] the parser's soft warnings, in order
        # @!attribute [r] result
        #   @return [ResultState] how far the reply got
        Observation = Data.define(:parse_error, :error, :warnings, :result) do
          def initialize(parse_error: nil, error: nil, warnings: [], result: ResultState.absent)
            result = ResultState.from_h(result) unless result.is_a?(ResultState)
            super(parse_error: parse_error&.to_s, error: error&.to_s, warnings: Array(warnings).map(&:to_s).freeze,
                  result: result)
          end

          # @return [Observation] a reply with a complete result and nothing else wrong
          def self.complete
            new(result: ResultState.complete)
          end

          # @param missing [Array<String>]
          # @return [Observation] a reply whose result is missing +missing+
          def self.incomplete(missing)
            new(result: ResultState.incomplete(missing))
          end

          # @param error [String]
          # @return [Observation] a reply the parser rejected
          def self.parse_failed(error)
            new(parse_error: error)
          end

          # @param error [String]
          # @return [Observation] a call or runner that failed
          def self.errored(error)
            new(error: error)
          end

          # @param hash [Hash]
          # @return [Observation]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(parse_error: h['parse_error'], error: h['error'], warnings: h['warnings'] || [],
                result: ResultState.from_h(h['result']))
          end

          # @param warning [String]
          # @return [Observation] a copy with +warning+ added
          def with_warning(warning)
            with(warnings: [*warnings, warning.to_s])
          end

          # @param result [ResultState]
          # @return [Observation] a copy with +result+
          def with_result(result)
            with(result: result)
          end

          # @return [Boolean] whether the parse was clean: no parser error and no warning
          def clean_parse?
            parse_error.nil? && warnings.empty?
          end

          # @return [Hash] the serde shape; empty fields are left out, as in Rust
          def to_h
            hash = {}
            hash['parse_error'] = parse_error unless parse_error.nil?
            hash['error'] = error unless error.nil?
            hash['warnings'] = warnings unless warnings.empty?
            hash['result'] = result.to_h
            hash
          end
        end

        # How one run went; the Rust +Outcome+, serde shape
        # +{"status": "degraded", "reason": "warning", "detail": "..."}+.
        # +reason+ is nil for +shipped+.
        Outcome = Data.define(:status, :reason, :detail) do
          def initialize(status:, reason: nil, detail: '')
            status = Conformance.enum(status, STATUSES, 'outcome status')
            reason = case status
                     when :shipped then nil
                     when :degraded then Conformance.enum(reason, DEGRADED_REASONS, 'degraded reason')
                     else Conformance.enum(reason, FAILED_REASONS, 'failed reason')
                     end
            super(status: status, reason: reason, detail: detail.to_s)
          end

          # @return [Outcome]
          def self.shipped
            new(status: :shipped)
          end

          # @return [Outcome]
          def self.degraded(reason, detail = '')
            new(status: :degraded, reason: reason, detail: detail)
          end

          # @return [Outcome]
          def self.failed(reason, detail = '')
            new(status: :failed, reason: reason, detail: detail)
          end

          # @param hash [Hash]
          # @return [Outcome]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(status: h.fetch('status'), reason: h['reason'], detail: h['detail'] || '')
          end

          # @return [Boolean]
          def shipped?
            status == :shipped
          end

          # @return [Boolean]
          def degraded?
            status == :degraded
          end

          # @return [Boolean]
          def failed?
            status == :failed
          end

          # Whether the outcome says something about the model's protocol
          # following: every degraded run, and a run that ended with no
          # result. A failed call says something about the network or the
          # provider instead, and is not counted.
          #
          # @return [Boolean]
          def protocol_problem?
            degraded? || (failed? && reason == :no_result)
          end

          # @return [String] the reason as a +snake_case+ string, or +shipped+
          def reason_name
            shipped? ? 'shipped' : reason.to_s
          end

          # @return [Hash] the serde shape; an empty detail is left out
          def to_h
            hash = { 'status' => status.to_s }
            hash['reason'] = reason.to_s unless reason.nil?
            hash['detail'] = detail unless detail.empty?
            hash
          end
        end

        # Classifies one run. The first rule that matches wins:
        #
        # 1. A parser error is +degraded+ (+parse_error+), with the error.
        # 2. Any other error is +failed+ (+error+).
        # 3. Any warning is +degraded+ (+warning+), even one after the result.
        # 4. A result missing a required part is +degraded+ (+incomplete_result+).
        # 5. A complete result is +shipped+.
        # 6. No result is +failed+ (+no_result+).
        #
        # These are open-design's conformance rules. A warning outranks a
        # missing result: a stream that warned and then died is
        # protocol-degraded, not merely incomplete.
        #
        # @param seen [Observation, Hash]
        # @return [Outcome]
        def self.classify(seen)
          seen = Observation.from_h(seen) if seen.is_a?(Hash)
          return Outcome.degraded(:parse_error, seen.parse_error) if seen.parse_error
          return Outcome.failed(:error, seen.error) if seen.error

          unless seen.warnings.empty?
            more = seen.warnings.length - 1
            detail = more.zero? ? seen.warnings.first : "#{seen.warnings.first} (and #{more} more)"
            return Outcome.degraded(:warning, detail)
          end

          case seen.result.state
          when :incomplete then Outcome.degraded(:incomplete_result, "missing: #{seen.result.missing.join(', ')}")
          when :complete then Outcome.shipped
          else Outcome.failed(:no_result)
          end
        end

        # One example's run; the Rust +ConformanceRow+.
        #
        # @!attribute [r] index
        #   @return [Integer] the example's position in the devset
        # @!attribute [r] outcome
        #   @return [Outcome] how it went
        # @!attribute [r] clean_parse
        #   @return [Boolean] whether the parse was clean
        Row = Data.define(:index, :outcome, :clean_parse) do
          def initialize(index:, outcome:, clean_parse:)
            outcome = Outcome.from_h(outcome) unless outcome.is_a?(Outcome)
            super(index: Integer(index), outcome: outcome, clean_parse: clean_parse ? true : false)
          end

          # Classifies +seen+ as row +index+.
          #
          # @param index [Integer]
          # @param seen [Observation]
          # @return [Row]
          def self.from_observation(index, seen)
            new(index: index, outcome: Conformance.classify(seen), clean_parse: seen.clean_parse?)
          end

          # @param hash [Hash]
          # @return [Row]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(index: h.fetch('index'), outcome: h.fetch('outcome'), clean_parse: h.fetch('clean_parse'))
          end

          # @return [Boolean]
          def clean_parse?
            clean_parse
          end

          # @return [Hash] the serde shape
          def to_h
            { 'index' => index, 'outcome' => outcome.to_h, 'clean_parse' => clean_parse }
          end
        end

        # One model's conformance to one module's protocol over a devset; the
        # Rust +ConformanceReport+. Rows are sorted by index.
        #
        # @example
        #   report.summary
        #   # => "mock-model on critique: 40.0% shipped, 80.0% clean (2/5 shipped, 2 degraded, 1 failed)"
        Report = Data.define(:v, :model, :module_name, :rows) do
          def initialize(model:, module_name:, rows:, v: REPORT_VERSION) # rubocop:disable Naming/MethodParameterName
            rows = rows.map { |r| r.is_a?(Row) ? r : Row.from_h(r) }.sort_by(&:index).freeze
            super(v: Integer(v), model: model.to_s, module_name: module_name.to_s, rows: rows)
          end

          # @param hash [Hash] the serde shape (+module+, not +module_name+)
          # @return [Report]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(v: h.fetch('v', REPORT_VERSION), model: h.fetch('model'), module_name: h.fetch('module'),
                rows: h.fetch('rows'))
          end

          # @return [Integer] how many runs there were
          def runs
            rows.length
          end

          # @return [Integer] how many shipped
          def shipped
            rows.count { |r| r.outcome.shipped? }
          end

          # @return [Integer] how many were degraded
          def degraded
            rows.count { |r| r.outcome.degraded? }
          end

          # @return [Integer] how many failed
          def failed
            rows.count { |r| r.outcome.failed? }
          end

          # @return [Integer] how many parsed cleanly
          def clean
            rows.count(&:clean_parse)
          end

          # @return [Float] shipped runs over all runs; 0.0 for an empty report
          def shipped_rate
            rate(shipped)
          end

          # @return [Float] clean parses over all runs; 0.0 for an empty report
          def clean_parse_rate
            rate(clean)
          end

          # @return [Row, nil] the first row whose outcome is a protocol
          #   problem (see {Outcome#protocol_problem?}), the one to mark a
          #   model's health with
          def first_protocol_problem
            rows.find { |r| r.outcome.protocol_problem? }
          end

          # @return [String] one line, as Rust's +summary+
          def summary
            format('%<model>s on %<mod>s: %<shipped>.1f%% shipped, %<clean>.1f%% clean ' \
                   '(%<n>d/%<runs>d shipped, %<degraded>d degraded, %<failed>d failed)',
                   model: model, mod: module_name, shipped: shipped_rate * 100, clean: clean_parse_rate * 100,
                   n: shipped, runs: runs, degraded: degraded, failed: failed)
          end

          # @return [Hash] the serde shape
          def to_h
            { 'v' => v, 'model' => model, 'module' => module_name, 'rows' => rows.map(&:to_h) }
          end

          def to_json(*args)
            to_h.to_json(*args)
          end

          private

          def rate(count)
            runs.zero? ? 0.0 : count.to_f / runs
          end
        end
      end
    end
  end
end
