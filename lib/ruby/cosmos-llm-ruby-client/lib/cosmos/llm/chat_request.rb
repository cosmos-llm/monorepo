# frozen_string_literal: true

require 'cosmos/llm/completion_request'
require 'cosmos/llm/tool_choice'
require 'cosmos/llm/tool_schema'

module Cosmos
  module Llm
    # How a {Chat} builds each request: for its own model, or for a
    # fallback ({ChatFallbacks}) with that fallback's client and settings.
    # Everything that shapes the request is applied here, so every route
    # gets it: the system prompt ({ChatInstructions}), the tools and the
    # toolsets' tools, the tool choice (relaxed after tool results), and
    # the context budget ({ChatContextBudget}), fitted to the route's model.
    #
    # @api private
    module ChatRequest
      private

      # The request for +model+ on +client+ with +chat_settings+, and the
      # {ContextBudget::Fit} its history went through (nil without a
      # budget).
      def build_request(model, client, chat_settings)
        protocol = protocol_class(client)
        fields = tool_fields(chat_settings.request_fields(after_tools: messages.last&.tool_result? || false),
                             protocol)
        fit = fit_for(chat_settings, fields, model, client)
        history = request_history(chat_settings, fit ? fit.messages : messages)
        request = CompletionRequest.from_options(model: model, messages: history, **fields)
        [chat_settings.with_cache(request, protocol), fit]
      end

      # +fields+ with the lowered tools (the chat's and its toolsets'), and
      # the {ToolChoice} checked against them (and left out with no tools).
      def tool_fields(fields, protocol)
        offered = tools + toolset_schemas
        fields[:tools] = ToolSchema.lower(offered, protocol) unless offered.empty?
        choice = fields[:tool_choice]
        return fields unless choice.is_a?(ToolChoice)

        choice.check!(ToolChoice.tool_names(offered), provider: provider&.to_s)
        offered.empty? ? fields.except(:tool_choice) : fields
      end
    end
  end
end
