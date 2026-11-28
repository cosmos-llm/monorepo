# frozen_string_literal: true

require 'json'
require 'cosmos/llm/cost_status'

module Cosmos
  module Llm
    # Token counts and charged cost for one model call (or a sum of them):
    # the normalized form of every provider's +usage+ block.
    #
    # Mirrors the Rust +Usage+ field for field, so {#to_h} and {.from_h}
    # read and write the same JSON
    # (+lib/rust/cosmos-llm-rust/tests/golden/usage_provenance.json+):
    #
    # - +prompt_tokens+: every input token the model saw, *including* cache
    #   reads and writes. Anthropic reports input without them; its protocol
    #   adds them back, so this means the same thing for every provider.
    # - +completion_tokens+: generated tokens, reasoning included.
    # - +total_tokens+: prompt plus completion.
    # - +cache_read_tokens+, +cache_write_tokens+: subsets of +prompt_tokens+.
    # - +cache_write_long_tokens+: the part of +cache_write_tokens+ written
    #   with Anthropic's one-hour TTL, which is billed at a higher rate.
    #   Ruby-only (the Rust reader ignores it); nil when not reported.
    # - +reasoning_tokens+: a subset of +completion_tokens+.
    # - +cost+: what the account was charged, in US dollars, when the
    #   provider says (OpenRouter, xAI). A figure computed from a price table
    #   is a different thing: see {Cost.for}.
    # - +accounting+: +:inclusive+ (the provider's native input count already
    #   held cached tokens, as OpenAI's does) or +:additive+ (Anthropic).
    # - +source+: +:provider+, +:estimated+ or +:derived+ (a sum).
    # - +cost_status+: a {CostStatus}.
    #
    # A count the provider did not report is nil, never 0, and so is a cost
    # nobody reported. {#to_h} leaves nil fields out; the Rust reader treats a
    # missing count as 0.
    #
    # @example
    #   usage = Cosmos::Llm::Usage.new(prompt_tokens: 100, completion_tokens: 5, cache_read_tokens: 80)
    #   usage.total_tokens    # => 105
    #   usage.uncached_input  # => 20
    #   usage.cost            # => nil
    Usage = Data.define(:prompt_tokens, :completion_tokens, :total_tokens, :cache_read_tokens, :cache_write_tokens,
                        :reasoning_tokens, :cost, :accounting, :source, :cost_status, :cache_write_long_tokens) do
      # Every field is optional and defaults to nil. +total_tokens+, when
      # not given, is the sum of the prompt and completion counts if both
      # are known.
      def initialize(**fields)
        fields = Usage::BLANK.merge(fields)
        prompt, completion = fields.values_at(:prompt_tokens, :completion_tokens)
        fields[:total_tokens] ||= prompt + completion if prompt && completion
        super(**fields, accounting: Usage.enum(fields[:accounting], Usage::ACCOUNTINGS, 'accounting'),
                        source: Usage.enum(fields[:source], Usage::SOURCES, 'source'),
                        cost_status: CostStatus.coerce(fields[:cost_status]))
      end

      # @api private
      def self.enum(value, allowed, what)
        return nil if value.nil?

        value = value.to_sym
        raise ArgumentError, "unknown #{what} #{value.inspect}" unless allowed.include?(value)

        value
      end

      # Reads the Rust serde shape.
      #
      # @param hash [Hash] string or symbol keys
      # @return [Usage]
      def self.from_h(hash)
        new(**members.to_h { |m| [m, hash.key?(m.to_s) ? hash[m.to_s] : hash[m]] })
      end

      # Coerces whatever a response or a caller hands over: a {Usage}, the
      # Rust hash shape, a provider's raw usage block (OpenAI, Anthropic or
      # Gemini keys, told apart by their names), or an object with
      # +prompt_tokens+ / +completion_tokens+ / +total_tokens+ readers.
      #
      # @param value [Object]
      # @return [Usage, nil] nil for nil or an empty hash
      def self.coerce(value)
        case value
        when nil then nil
        when Usage then value
        when Hash then value.empty? ? nil : from_wire(value)
        else
          if value.respond_to?(:prompt_tokens)
            new(prompt_tokens: value.prompt_tokens, completion_tokens: value.completion_tokens,
                total_tokens: value.respond_to?(:total_tokens) ? value.total_tokens : nil)
          end
        end
      end

      # @api private
      def self.from_wire(hash)
        hash = hash.transform_keys(&:to_s)
        _, file, name = Usage::WIRE_SHAPES.find { |keys, *| keys.any? { |k| hash.key?(k) } }
        return from_h(hash) unless file

        require "cosmos/llm/protocols/#{file}"
        Protocols.const_get(name).usage(hash)
      end

      # Sums records, nil-aware: nil when +list+ holds none.
      #
      # @param list [Array<Usage, Hash, nil>]
      # @return [Usage, nil]
      def self.sum(list)
        list.filter_map { |u| coerce(u) }.reduce(:+)
      end

      # Adds two records. A count is nil only when both are nil; nil + n is
      # n. The sum's +source+ is +:derived+, its +cost_status+ is the merge
      # of both ({CostStatus#merge}), and +accounting+ is kept only when both
      # agree.
      #
      # @param other [Usage, Hash, nil]
      # @return [Usage]
      def +(other)
        other = Usage.coerce(other)
        return self if other.nil?

        sums = (Usage::COUNTS + [:cost]).to_h { |f| [f, Usage.add(public_send(f), other.public_send(f))] }
        Usage.new(**sums, accounting: accounting == other.accounting ? accounting : nil, source: :derived,
                          cost_status: effective_cost_status.merge(other.effective_cost_status))
      end

      # @api private
      def self.add(left, right) = left.nil? || right.nil? ? left || right : left + right

      # Input tokens billed at the plain input rate: +prompt_tokens+ minus
      # cache reads and writes. The same for an inclusive and an additive
      # report of the same prompt.
      #
      # @return [Integer, nil] nil when +prompt_tokens+ is unknown
      def uncached_input
        return nil if prompt_tokens.nil?

        [prompt_tokens - cache_read_tokens.to_i - cache_write_tokens.to_i, 0].max
      end

      # The input figure as the provider reported it, before normalization.
      #
      # @return [Integer, nil]
      def native_input_tokens = accounting == :additive ? uncached_input : prompt_tokens

      # {#cost_status}, or what can be inferred when it was not recorded:
      # available with a cost, otherwise unpriced (+:not_reported+).
      #
      # @return [CostStatus]
      def effective_cost_status
        cost_status || (cost.nil? ? CostStatus.unpriced(:not_reported) : CostStatus.available)
      end

      # @return [Boolean] whether nothing at all was reported
      def empty? = Usage::COUNTS.all? { |f| public_send(f).nil? } && cost.nil?

      # The cost of this record at +pricing+, computed locally. Not the
      # charged {#cost}.
      #
      # @param pricing [Pricing, Hash, nil]
      # @return [Cost, nil] nil when the price or the counts are unknown
      def estimate_cost(pricing) = Cost.for(self, pricing)

      # Reads a field by its Rust name, for callers that indexed the raw
      # usage hash this replaced. +input_tokens+ is {#native_input_tokens}
      # and +output_tokens+ is +completion_tokens+.
      #
      # @deprecated read the field instead
      # @param key [String, Symbol]
      # @return [Object, nil]
      def [](key)
        key = key.to_sym
        return public_send(key) if Usage.members.include?(key)

        case key
        when :input_tokens then native_input_tokens
        when :output_tokens then completion_tokens
        end
      end

      # @return [Hash] the Rust serde shape, string keys, nil fields left out
      def to_h
        Usage.members.to_h do |m|
          value = public_send(m)
          value = value.to_s if value.is_a?(Symbol)
          value = value.to_h if value.is_a?(CostStatus)
          [m.to_s, value]
        end.compact
      end

      def to_json(*args) = to_h.to_json(*args)

      # @return [Integer, nil] {#reasoning_tokens}, by ruby_llm's name
      def thinking_tokens = reasoning_tokens
    end

    Usage::COUNTS = %i[prompt_tokens completion_tokens total_tokens cache_read_tokens cache_write_tokens
                       reasoning_tokens cache_write_long_tokens].freeze
    Usage::ACCOUNTINGS = %i[inclusive additive].freeze
    Usage::SOURCES = %i[provider estimated derived].freeze
    Usage::BLANK = Usage.members.to_h { |m| [m, nil] }.freeze
    # Raw usage blocks {Usage.coerce} recognizes: keys that mark the shape,
    # and the protocol that reads it. Anything else is read as the Rust
    # shape, which OpenAI's basic keys share.
    Usage::WIRE_SHAPES = [
      [%w[input_tokens output_tokens], 'anthropic_messages', :AnthropicMessages],
      [%w[promptTokenCount totalTokenCount], 'gemini', :Gemini],
      [%w[prompt_tokens_details completion_tokens_details cost_in_usd_ticks], 'chat_completions', :ChatCompletions]
    ].freeze
  end
end

require 'cosmos/llm/cost'
