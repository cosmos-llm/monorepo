# frozen_string_literal: true

require 'cosmos/llm/usage'
require 'cosmos/llm/inherited_usage'

module Cosmos
  module Llm
    # The usage a {Chat}'s tools spent on its behalf ({InheritedUsage}):
    # subagents' requests. It is part of {Chat#usage}, and kept apart here by
    # source, as the Rust core keeps a child's requests in the parent's
    # ledger marked inherited. Included into {Chat}; it keeps the figures in
    # the {ChatState} (+inherited+), so they are saved with the chat.
    module ChatInheritedUsage
      # Adds usage a tool spent for this chat: to {Chat#usage}, and to
      # {#inherited_usage} under +source+.
      #
      # @param usage [Usage, Hash]
      # @param source [String, Symbol] who spent it
      # @return [self]
      def add_inherited_usage(usage, source:)
        usage = Usage.coerce(usage)
        return self if usage.nil? || usage.empty?

        inherited = @state.inherited
        source = source.to_s
        @state = @state.with(usage: @state.usage + usage,
                             inherited: inherited.merge(source => usage + inherited[source]))
        self
      end

      # The part of {Chat#usage} spent by subagents.
      #
      # @return [Usage] empty when there was none
      def inherited_usage = Usage.sum(@state.inherited.values) || Usage.new

      # {#inherited_usage} by source (subagent name).
      #
      # @return [Hash{String => Usage}]
      def inherited_usage_by_source = @state.inherited

      # The part of {Chat#usage} spent by this chat's own requests.
      #
      # @return [Usage]
      def own_usage
        inherited = inherited_usage
        return @state.usage if inherited.empty?

        fields = (Usage::COUNTS + [:cost]).to_h do |f|
          total = @state.usage.public_send(f)
          [f, total && (total - (inherited.public_send(f) || 0))]
        end
        Usage.new(**fields, accounting: @state.usage.accounting, source: :derived,
                            cost_status: @state.usage.cost_status)
      end
    end
  end
end
