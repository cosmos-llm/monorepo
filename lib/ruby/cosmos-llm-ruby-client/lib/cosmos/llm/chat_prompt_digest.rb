# frozen_string_literal: true

require 'cosmos/llm/instrumentation'

module Cosmos
  module Llm
    # Prompt digests and cache drift for a {Chat} (+lib/TODO/-1101+ item 5):
    # a chat that builds its system prompt from a context-gem +PromptPlan+
    # reports the plan's +PlanDigest+, and how it drifted from the last one,
    # as a +prompt_digest+ event ({Instrumentation::PromptDigestEvent}), as
    # the Rust core writes +Record::PromptDigest+.
    #
    # The client does not depend on the context gem: a plan is anything with
    # +render+ and +digest+, and a digest anything with +to_h+ (the Rust
    # serde shape) and +diff(previous)+ giving a drift with +to_h+. The event
    # carries those hashes only: section kinds, labels, hashes and byte
    # counts, never prompt text.
    #
    # The last digest stays on the chat object, out of {Chat#state}: a chat
    # restored with {Chat.from_h} reports +no_previous+ unless it is given
    # the digest it last reported (+previous:+).
    module ChatPromptDigest
      # The drift of a chat's first digest, before any request.
      NEW_SESSION = { 'status' => 'miss', 'reason' => 'new_session' }.freeze

      # The drift of a digest with no earlier one to compare, on a chat
      # that already has history.
      NO_PREVIOUS = { 'status' => 'miss', 'reason' => 'no_previous' }.freeze

      # @return [Object, nil] the last digest {#report_prompt_digest} took
      attr_reader :prompt_digest

      # Sets the system prompt to +plan+'s rendering ({#with_instructions})
      # and reports its digest ({#report_prompt_digest}). Run the plan's
      # +prepare+ (or +ordered+) first, so the digest is of the prompt as
      # sent. Only the system sections are used.
      #
      # @param plan [#render, #digest] a +Cosmos::Llm::Context::PromptPlan+
      # @param previous [#to_h, nil] as {#report_prompt_digest}
      # @return [self]
      # @example
      #   chat.with_prompt_plan(builder.to_plan.prepare(profile))
      def with_prompt_plan(plan, previous: nil)
        with_instructions(plan.render)
        report_prompt_digest(plan.digest, previous: previous)
        self
      end

      # Reports +digest+ and its drift from +previous+ (default: the digest
      # this chat last reported) on the instrumentation bus, then keeps it
      # as the one to compare the next with. With no digest to compare,
      # the drift is +new_session+ on a chat with no messages yet and
      # +no_previous+ on one with history.
      #
      # @param digest [#to_h, #diff] a +Cosmos::Llm::Context::PlanDigest+
      # @param previous [Object, Hash, nil] a digest reported before, say
      #   by the process that saved this chat, or its +to_h+
      # @return [Hash] the drift, in the Rust serde shape
      def report_prompt_digest(digest, previous: nil)
        previous ||= @prompt_digest
        previous = digest.class.from_h(previous) if previous.is_a?(Hash) && digest.class.respond_to?(:from_h)
        drift = previous ? digest.diff(previous).to_h : first_drift
        @prompt_digest = digest
        Instrumentation.with_context(chat_id: id) { emit_prompt_digest(digest, drift) }
        drift
      end

      private

      def emit_prompt_digest(digest, drift)
        Instrumentation.emit('prompt_digest') do
          Instrumentation::PromptDigestEvent.new(digest: digest.to_h, drift: drift.to_h)
        end
      end

      def first_drift = messages.empty? ? NEW_SESSION : NO_PREVIOUS
    end
  end
end
