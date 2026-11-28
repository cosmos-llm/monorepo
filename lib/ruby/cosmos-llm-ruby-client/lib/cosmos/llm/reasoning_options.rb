# frozen_string_literal: true

# Loaded by cosmos/llm/reasoning, which defines Reasoning first.

module Cosmos
  module Llm
    # A model's +reasoning_options+ ({ModelInfo}), as models.dev lists them,
    # and how a {Reasoning} is fitted to them ({Reasoning#resolve}):
    #
    # - +:default+ becomes the middle of the model's effort levels
    #   (+:medium+ where listed), or a budget for a budget-only model;
    # - an effort the model does not list moves to the nearest one it does
    #   (the stronger on a tie); a model that takes only budgets gets the
    #   effort's budget;
    # - a budget is clamped to the entry's +min+ / +max+; a model that takes
    #   only efforts gets the nearest effort.
    #
    # A model that lists neither (only +toggle+, or nothing) gets the
    # setting as it is, +:default+ as +:medium+.
    #
    # @example
    #   options = Cosmos::Llm::ReasoningOptions.new([{ 'type' => 'effort', 'values' => %w[low high] }])
    #   options.apply(Cosmos::Llm::Reasoning.effort(:medium)) # => effort :high
    class ReasoningOptions
      # @param options [Array<Hash>] string keys
      def initialize(options)
        options = Array(options).grep(Hash)
        @efforts = options.select { |o| o['type'] == 'effort' }
                          .flat_map { |o| Array(o['values']) }.map(&:to_sym) & Reasoning::EFFORTS
        @budget = options.find { |o| o['type'] == 'budget_tokens' }
      end

      # @param reasoning [Reasoning] not off
      # @return [Reasoning]
      def apply(reasoning)
        case reasoning.type
        when :default then default(reasoning)
        when :effort then for_effort(reasoning)
        else for_budget(reasoning)
        end
      end

      private

      def default(reasoning)
        return as_effort(reasoning, middle) unless @efforts.empty?
        return as_budget(reasoning, Reasoning::BUDGETS[:medium]) if @budget

        as_effort(reasoning, :medium)
      end

      def middle = @efforts.include?(:medium) ? :medium : @efforts[(@efforts.size - 1) / 2]

      def for_effort(reasoning)
        return as_effort(reasoning, nearest(reasoning.effort)) unless @efforts.empty?
        return as_budget(reasoning, reasoning.budget_tokens) if @budget

        reasoning
      end

      def for_budget(reasoning)
        return as_budget(reasoning, reasoning.tokens) if @budget
        return as_effort(reasoning, nearest(reasoning.nearest_effort)) unless @efforts.empty?

        reasoning
      end

      def as_effort(reasoning, effort) = reasoning.with(type: :effort, effort: effort, tokens: nil)

      def as_budget(reasoning, tokens) = reasoning.with(type: :budget, effort: nil, tokens: clamp(tokens))

      def nearest(effort)
        return effort if @efforts.include?(effort)

        rank = Reasoning::EFFORTS.index(effort)
        @efforts.min_by { |e| [(Reasoning::EFFORTS.index(e) - rank).abs, -Reasoning::EFFORTS.index(e)] }
      end

      def clamp(tokens)
        tokens = [tokens, @budget['min']].max if @budget['min']
        tokens = [tokens, @budget['max']].min if @budget['max']
        tokens
      end
    end
  end
end
