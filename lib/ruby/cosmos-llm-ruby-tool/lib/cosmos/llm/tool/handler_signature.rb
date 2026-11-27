# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      # How a handler (an +execute+ block or a {Base#execute} method) takes
      # its arguments, read from its Ruby signature.
      #
      # - **Keywords** (+execute { |city:, units: 'c'| }+ or
      #   +def execute(city:, units: 'c')+): each input field is passed as a
      #   keyword. Fields the handler does not name are dropped unless it
      #   takes +**rest+. +tool_call:+ is reserved: when the handler names
      #   it, it gets the call being answered (a {Loop::ToolCall} in the
      #   loop, the +Block::ToolUse+ in a +Chat+, nil when the tool is called
      #   directly). Both have +id+, +name+ and +input+.
      # - **Positional**: the input Hash, then the call when the handler
      #   takes a second argument.
      #
      # With no parameters declared, a keyword handler's signature is also the
      # tool's schema ({#inferred_parameters}): a required keyword becomes a
      # required string parameter, an optional one an optional string.
      # Declare parameters to give them other types or descriptions.
      #
      # @api private
      class HandlerSignature
        # The keyword a handler names to receive the tool call.
        TOOL_CALL = :tool_call

        # @param handler [#call, nil]
        def initialize(handler)
          @handler = handler
          @params = handler.respond_to?(:parameters) ? handler.parameters : [%i[req params]]
        end

        # @return [Boolean] whether the handler takes keywords
        def keywords?
          @params.any? { |kind, _| %i[key keyreq keyrest].include?(kind) }
        end

        # @return [Boolean] whether it takes any keyword (+**rest+)
        def keyrest? = @params.any? { |kind, _| kind == :keyrest }

        # @return [Array<Symbol>] required keywords, +tool_call:+ aside
        def required_keywords = names(:keyreq)

        # @return [Array<Symbol>] optional keywords, +tool_call:+ aside
        def optional_keywords = names(:key)

        # @return [Array<Parameter>] the parameters the keywords imply
        def inferred_parameters
          return [] unless keywords?

          required = required_keywords
          (required + optional_keywords).map do |name|
            Parameter.new(name, type: :string, required: required.include?(name))
          end
        end

        # Calls the handler with +params+ (symbol keys) and +call+.
        #
        # @param params [Hash]
        # @param call [Object, nil]
        # @return [Object] what the handler returned
        def call(params, call)
          return @handler.call(**keyword_arguments(params, call)) if keywords?

          case positional_count
          when 0 then @handler.call
          when 1 then @handler.call(params)
          else @handler.call(params, call)
          end
        end

        private

        def names(kind)
          @params.filter_map { |k, name| name if k == kind && name != TOOL_CALL }
        end

        def accepts_tool_call?
          @params.any? { |kind, name| name == TOOL_CALL && %i[key keyreq].include?(kind) }
        end

        def keyword_arguments(params, call)
          args = params.transform_keys(&:to_sym)
          args.delete(TOOL_CALL)
          args = args.slice(*required_keywords, *optional_keywords) unless keyrest?
          args[TOOL_CALL] = call if accepts_tool_call?
          args
        end

        # Positional arguments the handler takes: lambdas and methods are
        # strict, a block takes what it names.
        def positional_count
          return 2 if @params.any? { |kind, _| kind == :rest }

          @params.count { |kind, _| %i[req opt].include?(kind) }
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
