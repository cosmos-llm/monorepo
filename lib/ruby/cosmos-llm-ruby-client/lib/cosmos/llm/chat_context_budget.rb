# frozen_string_literal: true

require 'json'
require 'cosmos/llm/context_budget'
require 'cosmos/llm/instrumentation'

module Cosmos
  module Llm
    # {#with_context_budget}: keeps the tool results a {Chat} sends within
    # a {ContextBudget}. The budget is a {ChatSettings} field, so it is
    # saved with the chat; it changes what each request carries, never the
    # transcript.
    module ChatContextBudget
      # Sets the context budget, until changed.
      #
      # - +per_result:+ a tool result longer than this is cut to its head
      #   and tail with a marker line;
      # - +per_request:+ when a request would be longer, the oldest results
      #   the model has seen are left out of it, a few at a time (+step:+),
      #   so the prompt-cache prefix holds between requests.
      #
      # Each is a share of the context window (+0.25+) or a token count
      # (+8_000+). +window:+ sets the window in tokens; without it the
      # model registry's is used, and a share does nothing for a model
      # the registry does not know. +with_context_budget(false)+ (or nil)
      # removes the budget. A request that cut something sends a
      # +context_trimmed+ event.
      #
      # @param budget [ContextBudget, Hash, false, nil] instead of the
      #   keywords
      # @param options [Hash] +per_result:+, +per_request:+, +window:+,
      #   +step:+, +chars_per_token:+ (see {ContextBudget})
      # @return [self]
      # @raise [ArgumentError] for a budget with neither limit, or a bad value
      # @example
      #   chat.with_context_budget(per_result: 0.1, per_request: 0.6)
      #   chat.with_context_budget(window: 32_000, per_request: 24_000, step: 2)
      def with_context_budget(budget = :keywords, **options)
        update_settings(context_budget: ContextBudget.coerce(budget == :keywords ? options : budget))
      end

      # What the budget would cut from the next request: the
      # {ContextBudget::Fit} of the history, or nil without a budget.
      #
      # @return [ContextBudget::Fit, nil]
      def context_fit = build_request(model, @client, settings).last

      private

      # The fit of the history for a request to +model+ on +client+: the
      # window is that model's, so a fallback to a smaller model is fitted
      # to its own window.
      def fit_for(chat_settings, fields, model, client)
        budget = chat_settings.context_budget
        return nil unless budget

        fixed = system_prompt(chat_settings).to_s.length + JSON.generate(fields[:tools] || []).length
        budget.fit(messages, window: budget.window || window_of(model, client), fixed_chars: fixed)
      end

      def window_of(model, client)
        model && ConfigContext.of(client).model_registry.find_any(model, provider: client.provider_slug)&.context_window
      end

      def report_fit(fit)
        return unless fit&.changed?

        Instrumentation.emit('context_trimmed') do
          Instrumentation::ContextTrimmedEvent.new(tokens_before: fit.tokens_before, tokens_after: fit.tokens_after,
                                                   truncated: fit.truncated.size, left_out: fit.left_out.size)
        end
      end
    end
  end
end
