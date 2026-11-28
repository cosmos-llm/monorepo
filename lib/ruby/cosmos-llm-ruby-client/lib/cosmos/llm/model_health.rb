# frozen_string_literal: true

require 'cosmos/llm/failure'

module Cosmos
  module Llm
    # Which models are sidelined right now, and why. Ports the Rust
    # +cosmos_llm::health+ module.
    #
    # {ModelInfo} holds static facts about a model; {ModelHealth} holds the
    # dynamic one: a model that kept failing at its provider is marked
    # degraded for a while, and fallback routing ({Chat#with_fallbacks})
    # skips it until the mark expires.
    #
    # - Marks are {HealthMark}s (model, reason, source, and when it was
    #   marked and expires, in Unix milliseconds). A mark is data, so a host
    #   can persist {ModelHealth#marks} and {ModelHealth#load} them back. The
    #   JSON shape is the Rust serde shape (golden +health_marks.json+).
    # - A mark past its expiry is gone on the next read, with no sweeper.
    # - The clock is injectable, so expiry is testable without sleeping.
    #
    # @example
    #   now = 1_000
    #   health = Cosmos::Llm::ModelHealth.new(clock: -> { now })
    #   health.mark('model-a', source: :conformance, reason: 'warning', ttl: 60)
    #   health.first_healthy(%w[model-a model-b]) # => "model-b"
    #   now = 61_000
    #   health.first_healthy(%w[model-a model-b]) # => "model-a"
    class ModelHealth
      # How long a mark lasts unless the writer says otherwise: 24 hours, in
      # seconds (Rust +DEFAULT_HEALTH_TTL+).
      DEFAULT_TTL = 24 * 60 * 60

      # Who can mark a model, as Rust's +HealthSource+.
      SOURCES = %i[conformance failure manual].freeze

      # The failure categories that say the model, or the provider serving
      # it, is unhealthy (Rust +implicates_model+). The others are about the
      # request (+context_length+, +invalid_request+, +content_filtered+),
      # the account (+authentication+, +insufficient_quota+), the caller
      # (+cancelled+, +aborted+, +limit_reached+, +configuration+), a tool,
      # or nothing known, and would fail the same way on the next model too.
      IMPLICATING = %i[model_not_found server rate_limit timeout network empty_output invalid_response
                       streaming].freeze

      # @param category [Symbol, String] a {Failure::CATEGORIES} name
      # @return [Boolean] whether a failure of +category+ is the model's or
      #   its provider's
      def self.implicates_model?(category) = IMPLICATING.include?(category.to_sym)

      # @param clock [#call, nil] returns Unix milliseconds; the system
      #   clock when nil
      def initialize(clock: nil)
        @clock = clock || -> { (Time.now.to_f * 1000).floor }
        @marks = {}
        @lock = Mutex.new
      end

      # Marks +model+ degraded for +ttl+ seconds from now, replacing any mark
      # it had. A zero +ttl+ writes a mark that is already expired.
      #
      # @param model [String]
      # @param source [Symbol] one of {SOURCES}
      # @param reason [String, Symbol] a +snake_case+ reason
      # @param detail [String]
      # @param ttl [Numeric] seconds
      # @return [HealthMark]
      def mark(model, source:, reason:, detail: '', ttl: DEFAULT_TTL)
        now = @clock.call
        mark = HealthMark.new(model: model.to_s, reason: reason.to_s, source: source, detail: detail.to_s,
                              marked_at_ms: now, expires_at_ms: now + (ttl * 1000).round)
        @lock.synchronize { @marks[mark.model] = mark }
        mark
      end

      # Marks +model+ after a request failure classified as +category+, if
      # {.implicates_model?} says the category is about the model or its
      # provider.
      #
      # @param model [String]
      # @param category [Symbol]
      # @param ttl [Numeric] seconds
      # @return [HealthMark, nil] the mark, or nil when nothing was written
      def mark_failure(model, category, ttl: DEFAULT_TTL)
        return nil unless self.class.implicates_model?(category)

        mark(model, source: :failure, reason: category, ttl: ttl)
      end

      # @param model [String]
      # @return [HealthMark, nil] the live mark; an expired one is removed
      def get(model)
        now = @clock.call
        @lock.synchronize do
          mark = @marks[model.to_s]
          next mark unless mark && now >= mark.expires_at_ms

          @marks.delete(model.to_s)
          nil
        end
      end

      # @param model [String]
      # @return [Boolean] whether +model+ has a live mark
      def degraded?(model) = !get(model).nil?

      # Removes +model+'s mark.
      #
      # @param model [String]
      # @return [Boolean] whether there was a live one
      def clear(model)
        now = @clock.call
        mark = @lock.synchronize { @marks.delete(model.to_s) }
        !mark.nil? && now < mark.expires_at_ms
      end

      # @return [Array<HealthMark>] every live mark, by model id; expired
      #   marks are removed
      def marks
        now = @clock.call
        @lock.synchronize do
          @marks.delete_if { |_, m| now >= m.expires_at_ms }
          @marks.sort.map(&:last)
        end
      end

      # Adds saved marks, keeping only those still live. A loaded mark
      # replaces one for the same model.
      #
      # @param saved [Array<HealthMark, Hash>]
      # @return [self]
      def load(saved)
        now = @clock.call
        live = saved.map { |m| HealthMark.coerce(m) }.select { |m| now < m.expires_at_ms }
        @lock.synchronize { live.each { |m| @marks[m.model] = m } }
        self
      end

      # @param candidates [Array<String>]
      # @return [Array<String>] +candidates+ without the degraded ones, in order
      def healthy(candidates) = candidates.reject { |m| degraded?(m) }

      # @param candidates [Array<String>]
      # @return [String, nil] the first candidate with no live mark: what
      #   fallback routing picks
      def first_healthy(candidates) = candidates.find { |m| !degraded?(m) }
    end

    # One model marked degraded; the Rust +HealthMark+.
    #
    # @!attribute [r] model
    #   @return [String] the model id, as routing names it
    # @!attribute [r] reason
    #   @return [String] why, as a +snake_case+ reason (+warning+, +server+, ...)
    # @!attribute [r] source
    #   @return [Symbol] who marked it, one of {ModelHealth::SOURCES}
    # @!attribute [r] detail
    #   @return [String] more about the reason; empty when the writer had none
    # @!attribute [r] marked_at_ms
    #   @return [Integer] Unix milliseconds
    # @!attribute [r] expires_at_ms
    #   @return [Integer] Unix milliseconds; reads at or after this see no mark
    HealthMark = Data.define(:model, :reason, :source, :detail, :marked_at_ms, :expires_at_ms) do
      def initialize(model:, reason:, source:, marked_at_ms:, expires_at_ms:, detail: '') # rubocop:disable Metrics/ParameterLists
        source = source.to_sym
        unless ModelHealth::SOURCES.include?(source)
          raise ArgumentError, "unknown health source #{source.inspect} (#{ModelHealth::SOURCES.join(', ')})"
        end

        super(model: model.to_s, reason: reason.to_s, source: source, detail: detail.to_s,
              marked_at_ms: Integer(marked_at_ms), expires_at_ms: Integer(expires_at_ms))
      end

      # @param hash [Hash] string or symbol keys
      # @return [HealthMark]
      def self.from_h(hash)
        h = hash.to_h.transform_keys(&:to_sym)
        new(**h.slice(*members).merge(detail: h[:detail] || ''))
      end

      # @param value [HealthMark, Hash]
      # @return [HealthMark]
      def self.coerce(value) = value.is_a?(HealthMark) ? value : from_h(value)

      # @return [Hash] string keys; an empty +detail+ is left out, as in Rust
      def to_h
        { 'model' => model, 'reason' => reason, 'source' => source.to_s, 'detail' => (detail unless detail.empty?),
          'marked_at_ms' => marked_at_ms, 'expires_at_ms' => expires_at_ms }.compact
      end
    end
  end
end
