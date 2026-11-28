# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # A run's token usage in the Rust +TokenUsage+ shape
      # (+cosmos-llm-rust-tool/src/agent.rs+): every count an Integer (a
      # count nobody reported is 0 here; the {Cosmos::Llm::Usage} it came
      # from keeps the nil), +steps+ the model turns, and +cost+ and
      # +cost_status+ only when known. It is the aggregate a {UsageLedger}
      # is checked against.
      #
      # @example
      #   TokenUsage.from_usage(Cosmos::Llm::Usage.new(prompt_tokens: 10, completion_tokens: 2)).total_tokens # => 12
      TokenUsage = Data.define(:prompt_tokens, :completion_tokens, :total_tokens, :cache_read_tokens,
                               :cache_write_tokens, :reasoning_tokens, :steps, :cost, :cost_status) do
        def initialize(prompt_tokens: 0, completion_tokens: 0, total_tokens: 0, cache_read_tokens: 0,
                       cache_write_tokens: 0, reasoning_tokens: 0, steps: 0, cost: nil, cost_status: nil)
          super(prompt_tokens: prompt_tokens.to_i, completion_tokens: completion_tokens.to_i,
                total_tokens: total_tokens.to_i, cache_read_tokens: cache_read_tokens.to_i,
                cache_write_tokens: cache_write_tokens.to_i, reasoning_tokens: reasoning_tokens.to_i,
                steps: steps.to_i, cost: cost&.to_f, cost_status: Cosmos::Llm::CostStatus.coerce(cost_status))
        end

        # One provider report as a one-request usage; +steps+ is +steps+.
        # +prompt_tokens+ keeps the {Cosmos::Llm::Usage} meaning (cached
        # input included) whatever the provider's accounting.
        #
        # @param usage [Cosmos::Llm::Usage, Hash, nil]
        # @param steps [Integer]
        # @return [TokenUsage]
        def self.from_usage(usage, steps: 0)
          usage = Cosmos::Llm::Usage.coerce(usage)
          return new(steps: steps) unless usage

          counts = (TokenUsage::COUNTS - [:steps]).to_h { |f| [f, usage.public_send(f)] }
          new(**counts, steps: steps, cost: usage.cost, cost_status: usage.effective_cost_status)
        end

        # @param hash [Hash] the serde shape; missing counts are 0
        # @return [TokenUsage]
        def self.from_h(hash)
          new(**members.to_h { |m| [m, RunFailures.field(hash, m)] }.compact)
        end

        # Adds two records, as the Rust +TokenUsage::add+: counts add, a cost
        # adds only when reported, and cost statuses merge
        # ({Cosmos::Llm::CostStatus#merge}).
        #
        # @param other [TokenUsage]
        # @return [TokenUsage]
        def +(other)
          sums = TokenUsage::COUNTS.to_h { |f| [f, public_send(f) + other.public_send(f)] }
          cost = self.cost.nil? && other.cost.nil? ? nil : self.cost.to_f + other.cost.to_f
          status = cost_status && other.cost_status ? cost_status.merge(other.cost_status) : nil
          status ||= cost_status || other.cost_status
          TokenUsage.new(**sums, cost: cost, cost_status: status)
        end

        # Prompt tokens billed at the plain input rate.
        #
        # @return [Integer]
        def uncached_input = [prompt_tokens - cache_read_tokens - cache_write_tokens, 0].max

        # Whether the token counts and the cost agree (+steps+ is not
        # compared: a step that reported no usage still counts as one).
        #
        # @param other [TokenUsage]
        # @return [Boolean]
        def same_counts?(other)
          same_cost = if cost.nil? || other.cost.nil? then cost.nil? && other.cost.nil?
                      else (cost - other.cost).abs <= 1e-9 * [cost.abs, other.cost.abs, 1.0].max
                      end
          same_cost && (TokenUsage::COUNTS - [:steps]).all? { |f| public_send(f) == other.public_send(f) }
        end

        # @return [Hash{String => Object}] the serde shape
        def to_h
          h = TokenUsage::COUNTS.to_h { |f| [f.to_s, public_send(f)] }
          h['cost'] = cost unless cost.nil?
          h['cost_status'] = cost_status.to_h if cost_status
          h
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # Counts {TokenUsage#+} sums.
      TokenUsage::COUNTS = %i[prompt_tokens completion_tokens total_tokens cache_read_tokens cache_write_tokens
                              reasoning_tokens steps].freeze

      # One provider request in a {UsageLedger}: its id (the provider's
      # response id, else the turn number; an inherited entry's is prefixed
      # with where it came from), the turn it was made in, the
      # {Cosmos::Llm::Usage} it reported (nil when it reported none), and
      # whether it was rolled up from a subagent. Mirrors the Rust
      # +LedgerEntry+.
      LedgerEntry = Data.define(:request_id, :turn, :usage, :inherited) do
        def initialize(request_id:, turn:, usage: nil, inherited: false)
          super(request_id: request_id.to_s, turn: Integer(turn), usage: Cosmos::Llm::Usage.coerce(usage),
                inherited: inherited ? true : false)
        end

        # @param hash [Hash] the serde shape
        # @return [LedgerEntry]
        def self.from_h(hash)
          f = ->(k) { RunFailures.field(hash, k) }
          usage = f.call(:usage)
          new(request_id: f.call(:request_id), turn: f.call(:turn), usage: usage && Cosmos::Llm::Usage.from_h(usage),
              inherited: f.call(:inherited))
        end

        # @return [TokenUsage] this request as one step
        def token_usage = TokenUsage.from_usage(usage, steps: 1)

        # @return [Hash{String => Object}] the serde shape
        def to_h
          h = { 'request_id' => request_id, 'turn' => turn }
          h['usage'] = usage.to_h if usage
          h['inherited'] = true if inherited
          h
        end
      end

      # Every request of a run, the aggregate the run reported, and whether
      # they agree. Mirrors the Rust +UsageLedger+
      # (+cosmos-llm-rust-tool/src/ledger.rs+) and round-trips its golden.
      #
      # A run's total hides two things: what the *first* request cost
      # ({#first}; later ones are warmed by prompt caching within the turn),
      # and whether the per-request figures add up ({#reconciles}: +true+,
      # +false+ for a mismatch, nil when it cannot be known because there is
      # no aggregate or a request reported no usage). Requests rolled up from
      # a subagent are marked +inherited+ and left out of {#total}, so the
      # owner never double counts a child; {#total_with_inherited} gives
      # both.
      #
      # Immutable: {#record}, {#inherit}, {#append} and {#close} return a new
      # ledger.
      #
      # @example
      #   ledger = UsageLedger.new.record(nil, 1, Cosmos::Llm::Usage.new(prompt_tokens: 100, completion_tokens: 10))
      #   ledger = ledger.close(ledger.total)
      #   ledger.first.request_id # => "1"
      #   ledger.reconciles       # => true
      UsageLedger = Data.define(:requests, :aggregate, :reconciles) do
        def initialize(requests: [], aggregate: nil, reconciles: nil)
          super(requests: requests.map { |e| e.is_a?(LedgerEntry) ? e : LedgerEntry.from_h(e) }.freeze,
                aggregate: aggregate.is_a?(Hash) ? TokenUsage.from_h(aggregate) : aggregate, reconciles: reconciles)
        end

        # @param hash [Hash] the serde shape
        # @return [UsageLedger]
        def self.from_h(hash)
          f = ->(k) { RunFailures.field(hash, k) }
          new(requests: Array(f.call(:requests)), aggregate: f.call(:aggregate), reconciles: f.call(:reconciles))
        end

        # Records one request; without a response id the turn stands in.
        #
        # @param request_id [String, nil]
        # @param turn [Integer]
        # @param usage [Cosmos::Llm::Usage, nil]
        # @return [UsageLedger]
        def record(request_id, turn, usage)
          with(requests: [*requests, LedgerEntry.new(request_id: request_id || turn, turn: turn, usage: usage)])
        end

        # Adds a request rolled up from a subagent: shown, but not in {#total}.
        #
        # @return [UsageLedger]
        def record_inherited(request_id, turn, usage)
          entry = LedgerEntry.new(request_id: request_id, turn: turn, usage: usage, inherited: true)
          with(requests: [*requests, entry])
        end

        # @return [LedgerEntry, nil] the owner's first request
        def first = own.first

        # @return [TokenUsage] the owner's requests, summed
        def total = sum(own)

        # @return [TokenUsage] what subagents used, summed (Rust +inherited()+)
        def inherited_usage = sum(requests.select(&:inherited))

        # @return [TokenUsage] own and inherited requests together
        def total_with_inherited = sum(requests)

        # Folds a child's ledger in: every entry, its own and its inherited
        # ones, marked inherited and its id prefixed with +prefix+.
        #
        # @param prefix [String]
        # @param child [UsageLedger]
        # @return [UsageLedger]
        def inherit(prefix, child)
          folded = child.requests.map { |e| e.with(request_id: "#{prefix}#{e.request_id}", inherited: true) }
          with(requests: [*requests, *folded])
        end

        # Appends a later run's requests and clears the aggregate.
        #
        # @param other [UsageLedger]
        # @return [UsageLedger]
        def append(other) = with(requests: [*requests, *other.requests], aggregate: nil, reconciles: nil)

        # Sets the aggregate the owner reported and checks it against the sum.
        #
        # @param aggregate [TokenUsage]
        # @return [UsageLedger]
        def close(aggregate)
          closed = with(aggregate: aggregate)
          closed.with(reconciles: closed.reconcile)
        end

        # Whether the own requests sum to the aggregate; see {#reconciles}.
        #
        # @return [Boolean, nil]
        def reconcile
          return nil if aggregate.nil? || own.any? { |e| e.usage.nil? }

          total.same_counts?(aggregate)
        end

        # @return [Hash{String => Object}] the serde shape
        def to_h
          h = { 'requests' => requests.map(&:to_h) }
          h['aggregate'] = aggregate.to_h if aggregate
          h['reconciles'] = reconciles unless reconciles.nil?
          h
        end

        def to_json(*args) = to_h.to_json(*args)

        private

        def own = requests.reject(&:inherited)

        def sum(entries) = entries.map(&:token_usage).reduce(TokenUsage.new, :+)
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
