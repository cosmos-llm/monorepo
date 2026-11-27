# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      # Represents a tool definition with parameters and execution logic.
      #
      # This class provides a DSL for defining tools that can be used with LLMs,
      # including parameter specifications, descriptions, and execution handlers.
      #
      # @example Define a tool
      #   tool = Definition.new(:calculator) do
      #     description 'A simple calculator'
      #     parameter :operation, type: :string, required: true
      #     parameter :a, type: :number, required: true
      #     parameter :b, type: :number, required: true
      #     execute { |params| params[:a] + params[:b] }
      #   end
      #
      # @see Tool
      class Definition
        # @return [Symbol] The name of the tool
        attr_reader :name

        # @return [String] The description of the tool
        attr_accessor :description

        # @return [Array<Parameter>] The parameters for this tool
        attr_reader :parameters

        # @return [Proc] The execution handler
        attr_accessor :handler

        # Initializes a new tool definition.
        #
        # @param name [Symbol, String] The name of the tool
        # @yield Block to configure the tool using the DSL
        # @return [Definition] A new tool definition
        def initialize(name, &)
          raise ArgumentError, 'Tool name cannot be nil' if name.nil?

          @name = name.to_s.to_sym
          @description = ''
          @parameters = []
          @handler = nil
          @effect = nil
          @effect_fn = nil
          instance_eval(&) if block_given?
        end

        # Sets the description for the tool.
        #
        # @param text [String] The description text
        # @return [String] The description
        # @example Set description
        #   description 'Calculates the sum of two numbers'
        def description(text = nil)
          @description = text unless text.nil?
          @description
        end

        # Adds a parameter to the tool.
        #
        # @param name [Symbol, String] The parameter name
        # @param options [Hash] Parameter options
        # @option options [Symbol] :type The parameter type (:string, :number, :boolean, :array, :object)
        # @option options [String] :description Parameter description
        # @option options [Boolean] :required Whether the parameter is required
        # @option options [Array] :enum Allowed values for the parameter
        # @option options [Object] :default Default value
        # @return [Parameter] The created parameter
        # @example Add a parameter
        #   parameter :name, type: :string, required: true, description: 'User name'
        def parameter(name, **)
          param = Parameter.new(name, **)
          @parameters << param
          param
        end

        # Sets the execution handler for the tool.
        #
        # The block receives a hash of parameter values and should return
        # the result of the tool execution.
        #
        # @yield [params] The execution block
        # @yieldparam params [Hash] The validated parameter values
        # @return [Proc] The handler
        # @example Set execution handler
        #   execute do |params|
        #     "Hello, #{params[:name]}!"
        #   end
        def execute(block = nil, &blk)
          @handler = blk || block if blk || block
          @handler
        end

        # Sets what calls to this tool can change, for the {LoopGuard}: a
        # static effect, or a block that derives it per call from the input.
        #
        # A shell tool uses the block to report +cat+ as read-only and +rm+ as
        # not. Without either, calls are +:unknown+, which the guard counts as
        # progress when they succeed.
        #
        # @param value [Symbol, String, nil] one of {EFFECTS}
        # @yield [input] the call's raw input (usually string keys)
        # @yieldreturn [Symbol] one of {EFFECTS}
        # @return [Symbol, nil] the static effect
        # @example A read-only tool
        #   effect :read_only
        # @example Per call
        #   effect { |input| ShellEffect.command_effect(input['command'] || input[:command]) }
        def effect(value = nil, &block)
          @effect = Tool.effect(value) unless value.nil?
          @effect_fn = block if block
          @effect
        end

        # The effect of one call: the {#effect} block if set, else the static
        # effect, else +:unknown+.
        #
        # @param input [Hash] the call's input
        # @return [Symbol] one of {EFFECTS}
        def call_effect(input = {})
          return Tool.effect(@effect_fn.call(input)) if @effect_fn

          @effect || :unknown
        end

        # Calls the tool with the given parameters.
        #
        # @param params [Hash] The parameter values
        # @return [Object] The result of the tool execution
        # @raise [ValidationError] If parameter validation fails
        # @raise [ExecutionError] If the tool execution fails
        # @example Call the tool
        #   result = tool.call(name: 'Alice')
        def call(params = {})
          Executor.execute(self, params)
        end

        # Generates an OpenAI function schema for this tool.
        #
        # @return [Hash] The OpenAI function schema
        # @example Generate OpenAI schema
        #   schema = tool.to_openai_schema
        def to_openai_schema
          Schemas::OpenAi.generate(self)
        end

        # Generates an Anthropic tool schema for this tool.
        #
        # @return [Hash] The Anthropic tool schema
        # @example Generate Anthropic schema
        #   schema = tool.to_anthropic_schema
        def to_anthropic_schema
          Schemas::Anthropic.generate(self)
        end

        # Generates a generic JSON schema for this tool.
        #
        # @return [Hash] The JSON schema
        # @example Generate JSON schema
        #   schema = tool.to_json_schema
        def to_json_schema
          Schemas::JsonSchema.generate(self)
        end

        # Converts the tool to a hash representation.
        #
        # @return [Hash] Hash with name, description, parameters, and
        #   has_handler, plus effect when a static one is set
        def to_h
          h = {
            name: @name,
            description: @description,
            parameters: @parameters.map(&:to_h),
            has_handler: !@handler.nil?
          }
          h[:effect] = @effect if @effect
          h
        end

        # Returns a string representation of the tool.
        #
        # @return [String] String representation
        def to_s
          "#<Tool:#{@name} params=#{@parameters.length}>"
        end

        # Inspects the tool.
        #
        # @return [String] Detailed string representation
        def inspect
          "#<Cosmos::Llm::Tool::Definition:0x#{object_id.to_s(16)} @name=#{@name.inspect} @parameters=#{@parameters.inspect}>"
        end

        private

        # Converts a parameter type to JSON schema type.
        #
        # @param type [Symbol] The parameter type
        # @return [String] The JSON schema type
        # @raise [ArgumentError] If type is unknown
        def json_schema_type(type)
          case type
          when :number then 'number'
          when :integer then 'integer'
          when :boolean then 'boolean'
          when :array then 'array'
          when :object then 'object'
          when :string then 'string'
          else
            raise ArgumentError, "Unknown parameter type: #{type}"
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
