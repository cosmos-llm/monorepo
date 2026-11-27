# frozen_string_literal: true

require 'cosmos/llm/usage'

module Cosmos
  module Llm
    # Prices in US dollars per million tokens. Mirrors the Rust +Pricing+:
    # +cache_read+ and +cache_write+, when nil, bill at the +input+ price.
    # Output includes reasoning.
    Pricing = Data.define(:input, :output, :cache_read, :cache_write) do
      def initialize(input:, output:, cache_read: nil, cache_write: nil)
        super
      end

      # @param value [Pricing, Hash, nil]
      # @return [Pricing, nil]
      def self.coerce(value)
        value.is_a?(Hash) ? from_h(value) : value
      end

      # @param hash [Hash] string or symbol keys
      # @return [Pricing]
      def self.from_h(hash)
        new(**members.to_h { |m| [m, hash.key?(m.to_s) ? hash[m.to_s] : hash[m]] })
      end

      # @return [Hash] the Rust serde shape
      def to_h = super.transform_keys(&:to_s).compact

      # @return [Hash{Symbol => Float}] the rate for each {Cost} component,
      #   cache prices falling back to the input price
      def rates
        { input: input, output: output, cache_read: cache_read || input, cache_write: cache_write || input }
      end
    end

    # A cost computed from a {Usage} and a {Pricing}, per component, in
    # +currency+ (always +'USD'+ for now). +input+ is uncached input only.
    #
    # This is an estimate. What a provider says it charged is
    # {Usage#cost}; the two are never mixed.
    Cost = Data.define(:input, :output, :cache_read, :cache_write, :total, :currency) do
      # +total+ defaults to the sum of the components, +currency+ to USD.
      def initialize(**parts)
        parts[:total] ||= parts.values_at(:input, :output, :cache_read, :cache_write).sum
        parts[:currency] ||= 'USD'
        super
      end

      # Prices +usage+ at +pricing+, as the Rust +ModelInfo::estimate_cost+.
      #
      # @param usage [Usage, Hash, nil]
      # @param pricing [Pricing, Hash, nil]
      # @return [Cost, nil] nil when there is no price, or no prompt or
      #   completion count: an unknown cost is nil, never 0
      def self.for(usage, pricing)
        usage = Usage.coerce(usage)
        pricing = Pricing.coerce(pricing)
        return nil if pricing.nil? || usage&.prompt_tokens.nil? || usage.completion_tokens.nil?

        new(**pricing.rates.to_h { |part, rate| [part, per_million(usage.public_send(Cost::TOKENS[part]), rate)] })
      end

      # @api private
      def self.per_million(tokens, price) = tokens.to_i * price / 1_000_000.0

      # @return [Hash] string keys
      def to_h = super.transform_keys(&:to_s)
    end

    # The {Usage} reader each {Cost} component is priced from.
    Cost::TOKENS = { input: :uncached_input, output: :completion_tokens, cache_read: :cache_read_tokens,
                     cache_write: :cache_write_tokens }.freeze
  end
end
