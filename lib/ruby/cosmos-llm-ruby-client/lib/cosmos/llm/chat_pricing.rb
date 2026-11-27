# frozen_string_literal: true

require 'cosmos/llm/cost'
require 'cosmos/llm/model_registry'

module Cosmos
  module Llm
    # What a {Chat} knows about its models from the {ModelRegistry}: limits
    # for the current model and the estimated cost of the history.
    # Included into {Chat}; it reads only +model+, +provider+ and
    # +messages+.
    module ChatPricing
      # What the registry knows about the chat's current model: the
      # provider's entry, else any provider's.
      #
      # @param registry [ModelRegistry]
      # @return [ModelInfo, nil]
      def model_info(registry: Cosmos::Llm.model_registry)
        model && registry.find_any(model, provider: provider)
      end

      # The estimated cost of the replies in the history, each priced at the
      # list prices of the model that wrote it (+meta[:model]+ and
      # +meta[:provider]+, else the chat's). Unlike {Chat#usage}, replies
      # dropped by {Chat#truncate_to} are not counted. A charged figure,
      # where the provider reports one, is +usage.cost+; the two are never
      # mixed.
      #
      # @param registry [ModelRegistry]
      # @return [Cost, nil] nil when no reply reported usage, or when any
      #   reply's model has no known price
      def cost(registry: Cosmos::Llm.model_registry)
        replies = messages.select { |m| m.role == :assistant && m.meta[:usage] }
        Cost.sum(replies.map { |reply| reply_cost(registry, reply.meta) })
      end

      private

      def reply_cost(registry, meta)
        Cost.for(meta[:usage], registry.find_any(meta[:model] || model, provider: meta[:provider] || provider))
      end
    end
  end
end
