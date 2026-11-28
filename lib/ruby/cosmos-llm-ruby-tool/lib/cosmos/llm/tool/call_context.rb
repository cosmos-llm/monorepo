# frozen_string_literal: true

module Cosmos
  module Llm
    # Tool helpers (see +cosmos/llm/tool.rb+).
    module Tool
      # The call a tool is running for, and where its progress goes. The
      # loop sets one around each dispatch; it is fiber-local, so it reaches
      # the handler (and anything it calls) without being passed along.
      #
      # @api private
      CallContext = Struct.new(:call, :on_progress, keyword_init: true)

      # One progress report from a running tool: what +progress+ was given,
      # plus the call it belongs to.
      #
      # @example
      #   ToolProgress.new(call_id: 'call_1', name: 'index', message: 'file 3 of 9', value: 3, total: 9).to_h
      #   # => { "call_id" => "call_1", "name" => "index", "message" => "file 3 of 9", "value" => 3, "total" => 9 }
      ToolProgress = Data.define(:call_id, :name, :message, :value, :total) do
        def initialize(message:, call_id: nil, name: nil, value: nil, total: nil)
          super(call_id: call_id&.to_s, name: name&.to_s, message: message.to_s, value: value, total: total)
        end

        # @return [Hash] string keys; nil fields left out
        def to_h
          { 'call_id' => call_id, 'name' => name, 'message' => message, 'value' => value, 'total' => total }.compact
        end
      end

      # Fiber-local key for the current {CallContext}.
      CALL_CONTEXT_KEY = :cosmos_llm_tool_call_context
      private_constant :CALL_CONTEXT_KEY

      class << self
        # Runs the block with +call+ as the current call and +on_progress+
        # receiving each {ToolProgress}.
        #
        # @param call [Object, nil] the call (a {Loop::ToolCall})
        # @param on_progress [#call, nil]
        # @return [Object] the block's value
        def with_call(call, on_progress: nil)
          previous = Thread.current[CALL_CONTEXT_KEY]
          Thread.current[CALL_CONTEXT_KEY] = CallContext.new(call: call, on_progress: on_progress)
          yield
        ensure
          Thread.current[CALL_CONTEXT_KEY] = previous
        end

        # @return [Object, nil] the call the current tool is running for
        def current_call = Thread.current[CALL_CONTEXT_KEY]&.call

        # Reports progress from inside a tool. Outside a loop (a direct
        # +tool.call+), it does nothing.
        #
        # @param message [String] what the tool is doing
        # @param value [Numeric, nil] how far along it is
        # @param total [Numeric, nil] where +value+ ends
        # @return [nil]
        # @example
        #   execute do |params|
        #     params[:urls].each_with_index do |url, i|
        #       Cosmos::Llm::Tool.progress("fetching #{url}", value: i, total: params[:urls].size)
        #     end
        #   end
        def progress(message, value: nil, total: nil)
          context = Thread.current[CALL_CONTEXT_KEY]
          return nil unless context&.on_progress

          call = context.call
          context.on_progress.call(ToolProgress.new(call_id: call.respond_to?(:id) ? call.id : nil,
                                                    name: call.respond_to?(:name) ? call.name : nil,
                                                    message: message, value: value, total: total))
          nil
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
