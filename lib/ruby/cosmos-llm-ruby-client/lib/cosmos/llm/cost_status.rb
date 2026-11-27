# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # Whether a {Usage} has a cost figure, and if not, why not.
    #
    # +type+ is +:available+, +:unpriced+ or +:not_metered+. An unpriced
    # status has a +reason+: +:not_reported+ (the provider bills the call but
    # did not say what it charged), +:no_pricing+ (no price is known for the
    # model) or +:partial+ (a sum of priced and unpriced calls, so any figure
    # is a floor).
    #
    # Mirrors the Rust +CostStatus+ (+{"type": "unpriced", "reason":
    # "not_reported"}+). A nil cost and a zero cost must never be confused;
    # this says how to read a nil one.
    CostStatus = Data.define(:type, :reason) do
      def initialize(type:, reason: nil)
        type = type.to_sym
        raise ArgumentError, "unknown cost status #{type.inspect}" unless CostStatus::TYPES.include?(type)

        reason = reason&.to_sym
        if type == :unpriced && !CostStatus::REASONS.include?(reason)
          raise ArgumentError, "unknown unpriced reason #{reason.inspect}"
        end

        super(type: type, reason: type == :unpriced ? reason : nil)
      end

      # @return [CostStatus]
      def self.available = new(type: :available)

      # @return [CostStatus]
      def self.not_metered = new(type: :not_metered)

      # @param reason [Symbol] +:not_reported+, +:no_pricing+ or +:partial+
      # @return [CostStatus]
      def self.unpriced(reason) = new(type: :unpriced, reason: reason)

      # @param value [CostStatus, Hash, Symbol, nil]
      # @return [CostStatus, nil]
      def self.coerce(value)
        case value
        when nil, CostStatus then value
        when Hash then from_h(value)
        else new(type: value)
        end
      end

      # @param hash [Hash] string or symbol keys
      # @return [CostStatus]
      def self.from_h(hash)
        new(type: hash['type'] || hash[:type], reason: hash['reason'] || hash[:reason])
      end

      # @return [Hash] the Rust serde shape
      def to_h = { 'type' => type.to_s, 'reason' => reason&.to_s }.compact

      def to_json(*args) = to_h.to_json(*args)

      def available? = type == :available

      # The status of a sum of two records, as the Rust +CostStatus::merge+:
      # not-metered calls add nothing, a priced call summed with an unpriced
      # one is +:partial+, and two unpriced calls keep the first reason.
      #
      # @param other [CostStatus]
      # @return [CostStatus]
      def merge(other)
        return other if type == :not_metered
        return self if other.type == :not_metered
        return self if type == other.type

        type == :unpriced && other.type == :unpriced ? self : CostStatus.unpriced(:partial)
      end
    end

    CostStatus::TYPES = %i[available unpriced not_metered].freeze
    CostStatus::REASONS = %i[not_reported no_pricing partial].freeze
  end
end
