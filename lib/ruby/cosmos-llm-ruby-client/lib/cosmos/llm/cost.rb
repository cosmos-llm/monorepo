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

      # @param value [Pricing, Hash, ModelInfo, nil] a {ModelInfo} gives its +pricing+
      # @return [Pricing, nil]
      def self.coerce(value)
        return from_h(value) if value.is_a?(Hash)

        value.respond_to?(:pricing) ? value.pricing : value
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
      # @param pricing [Pricing, Hash, ModelInfo, nil]
      # @return [Cost, nil] nil when there is no price, or no prompt or
      #   completion count: an unknown cost is nil, never 0
      def self.for(usage, pricing)
        usage = Usage.coerce(usage)
        pricing = Pricing.coerce(pricing)
        return nil if pricing.nil? || usage&.prompt_tokens.nil? || usage.completion_tokens.nil?

        new(**pricing.rates.to_h { |part, rate| [part, part_cost(usage, pricing, part, rate)] })
      end

      # @api private
      def self.part_cost(usage, pricing, part, rate)
        cost = per_million(usage.public_send(Cost::TOKENS[part]), rate)
        part == :cache_write ? cost + long_write_premium(usage, pricing) : cost
      end

      # What one-hour cache writes cost above the five-minute write rate:
      # Anthropic bills them at twice the input price.
      #
      # @api private
      def self.long_write_premium(usage, pricing)
        long = usage.cache_write_long_tokens.to_i
        return 0.0 if long.zero?

        per_million(long, (2 * pricing.input) - pricing.rates[:cache_write])
      end

      # Prices +usage+ at the list prices the {ModelRegistry} has for
      # +model+.
      #
      # @param usage [Usage, Hash, nil]
      # @param model [String] a model id or alias
      # @param provider [Symbol, String, nil] see {ModelRegistry#find}
      # @param registry [ModelRegistry]
      # @return [Cost, nil] nil for an unknown or unpriced model
      def self.for_model(usage, model, provider: nil, registry: Cosmos::Llm.model_registry)
        self.for(usage, registry.find(model, provider: provider))
      end

      # The {CostStatus} of an estimate at +pricing+: available with a
      # price, otherwise unpriced with reason +:no_pricing+, never a zero.
      #
      # @param pricing [Pricing, Hash, ModelInfo, nil]
      # @return [CostStatus]
      def self.status_for(pricing)
        Pricing.coerce(pricing) ? CostStatus.available : CostStatus.unpriced(:no_pricing)
      end

      # Adds costs up, component by component.
      #
      # @param costs [Array<Cost, nil>]
      # @return [Cost, nil] nil when the list is empty or any cost is nil:
      #   a sum with an unknown part is unknown, not an undercount
      def self.sum(costs)
        costs = costs.to_a
        return nil if costs.empty? || costs.any?(&:nil?)

        new(**%i[input output cache_read cache_write total].to_h { |part| [part, costs.sum(&part)] })
      end

      # @api private
      def self.per_million(tokens, price) = tokens.to_i * price / 1_000_000.0

      # @param other [Cost, nil]
      # @return [Cost, nil] see {.sum}
      def +(other) = Cost.sum([self, other])

      # @return [Hash] string keys
      def to_h = super.transform_keys(&:to_s)
    end

    # The {Usage} reader each {Cost} component is priced from.
    Cost::TOKENS = { input: :uncached_input, output: :completion_tokens, cache_read: :cache_read_tokens,
                     cache_write: :cache_write_tokens }.freeze
  end
end
