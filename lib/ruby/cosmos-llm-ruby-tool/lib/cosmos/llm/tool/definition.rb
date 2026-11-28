# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      # Represents a tool definition with parameters and execution logic.
      #
      # This class provides a DSL for defining tools that can be used with LLMs,
      # including parameter specifications, descriptions, and execution handlers.
      # A Definition is a {Spec} (its {#spec}, plain data) plus what cannot be
      # data: the handler, the per-call effect block and the +rescue_from+
      # handlers. For tools written as classes, see {Base}.
      #
      # Parameters come from one of:
      #
      # - +parameter+ and the type helpers of {ParameterDSL} (+string+,
      #   +integer+, +array :ids, of: :integer+, +object :addr do ... end+);
      # - +parameters(json_schema)+, a raw JSON Schema for the whole input;
      # - nothing: the +execute+ block's keywords
      #   (+execute { |city:, units: 'c'| }+) are read as string parameters,
      #   required when the keyword is.
      #
      # @example Define a tool
      #   tool = Definition.new(:calculator) do
      #     description 'A simple calculator'
      #     parameter :operation, type: :string, required: true
      #     parameter :a, type: :number, required: true
      #     parameter :b, type: :number, required: true
      #     execute { |params| params[:a] + params[:b] }
      #   end
      # @example Ask before running
      #   Definition.new(:remove) do
      #     string :path, required: true
      #     requires_approval
      #     preview { |input| { 'command' => "rm -r #{input['path']}" } }
      #     execute { |path:| FileUtils.rm_r(path) && "removed #{path}" }
      #   end
      # @example Shape a failure for the model
      #   Definition.new(:fetch) do
      #     string :url, required: true
      #     rescue_from(SocketError) { |e| { error: "could not reach the host: #{e.message}" } }
      #     execute { |url:| Net::HTTP.get(URI(url)) }
      #   end
      #
      # @see Tool
      class Definition
        include ParameterDSL
        include Approvals

        # @return [Symbol] The name of the tool
        attr_reader :name

        # @return [String] The description of the tool
        attr_writer :description

        # @return [Proc] The execution handler
        attr_accessor :handler

        # Builds a definition from a {Spec} and a handler.
        #
        # @param spec [Spec, Hash] a Spec or its +to_h+
        # @yield [params] the handler
        # @return [Definition]
        def self.from_spec(spec, &handler)
          spec = Spec.from_h(spec) if spec.is_a?(Hash)
          new(spec.name) do
            description spec.description
            spec.parameters.each { |param| add_parameter(param) }
            parameters(spec.input_schema) if spec.input_schema
            effect spec.effect if spec.effect
            timeout spec.timeout if spec.timeout_ms
            idempotent spec.idempotent
            billable spec.billable
            exclusive spec.exclusive
            execute(&handler) if handler
          end
        end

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
          @input_schema = nil
          @handler = nil
          @effect = nil
          @effect_fn = nil
          @rescues = []
          @timeout = nil
          @idempotent = false
          @billable = false
          @exclusive = false
          @approval = nil
          @single_use = nil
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
        # @option options [Symbol, Hash, Parameter] :items what an array holds
        # @return [Parameter] The created parameter
        # @example Add a parameter
        #   parameter :name, type: :string, required: true, description: 'User name'
        def parameter(name, **, &) = super

        # Appends a built {Parameter}.
        #
        # @param param [Parameter]
        # @return [Parameter]
        def add_parameter(param)
          @parameters << param
          param
        end

        # The tool's parameters, or sets them.
        #
        # With no arguments, returns the declared parameters, or the ones the
        # +execute+ block's keywords imply when none are declared and no raw
        # schema is set. With a Hash, sets a raw JSON Schema for the whole
        # input (an object schema); the tool then has no parameter list. With
        # a block, evaluates the {ParameterDSL} helpers in it.
        #
        # @param schema [Hash, nil] a JSON Schema
        # @return [Array<Parameter>]
        # @example A raw schema
        #   parameters type: 'object',
        #              properties: { 'ids' => { type: 'array', items: { type: 'integer' } } },
        #              required: ['ids']
        def parameters(schema = nil, &)
          self.input_schema = schema if schema
          instance_eval(&) if block_given?
          return @parameters unless @parameters.empty? && @input_schema.nil?

          inferred_parameters
        end

        # @return [Hash, nil] the raw JSON Schema (string keys), when one was set
        attr_reader :input_schema

        # Sets the raw JSON Schema for the input.
        #
        # @param schema [Hash] an object schema
        # @raise [ArgumentError] when it is not a Hash
        def input_schema=(schema)
          raise ArgumentError, "parameters needs a JSON Schema Hash, got #{schema.class}" unless schema.is_a?(Hash)

          @input_schema = JSON.parse(JSON.generate(schema)).freeze
        end

        # Sets the execution handler for the tool.
        #
        # The block receives a hash of parameter values and should return
        # the result of the tool execution: a String, a Hash (sent as JSON),
        # content blocks (an image, a document, or text and an image), or an
        # {Outcome}. A block that takes keywords gets each field as a keyword
        # instead (see {HandlerSignature}); +tool_call:+ receives the call.
        #
        # @yield [params] The execution block
        # @yieldparam params [Hash] The validated parameter values
        # @return [Proc] The handler
        # @example Set execution handler
        #   execute do |params|
        #     "Hello, #{params[:name]}!"
        #   end
        # @example Keywords
        #   execute { |name:, greeting: 'Hello'| "#{greeting}, #{name}!" }
        def execute(block = nil, &blk)
          @handler = blk || block if blk || block
          @handler
        end

        # Shapes an error the handler raised into the result the model sees.
        #
        # The handler gets the error (and the input, symbol keys, when it
        # takes two arguments). Its return value is the result, sent with +is_error+
        # set unless it returns an {Outcome}. The last matching declaration
        # wins, as in Rails. An error nothing rescues becomes a structured
        # +{"error": ...}+ result in the loop, and raises from {#call}.
        #
        # @param classes [Array<Class>] exception classes
        # @param with [Symbol, Proc, nil] a method name (on the tool) or a proc
        # @yield [error, params] the handler, instead of +with:+
        # @return [void]
        # @raise [ArgumentError] without a handler or a class
        # @example
        #   rescue_from Errno::ENOENT, with: ->(e) { { error: "no such file: #{e.message}" } }
        def rescue_from(*classes, with: nil, &block)
          handler = with || block
          raise ArgumentError, 'rescue_from needs with: or a block' unless handler
          raise ArgumentError, 'rescue_from needs at least one exception class' if classes.empty?

          @rescues << [classes, handler]
        end

        # The +rescue_from+ handler for +error+, if any.
        #
        # @param error [Exception]
        # @return [Symbol, Proc, nil]
        def rescue_handler_for(error)
          @rescues.reverse_each do |classes, handler|
            return handler if classes.any? { |klass| error.is_a?(klass) }
          end
          nil
        end

        # Runs a +rescue_from+ handler.
        #
        # @api private
        def run_rescue(handler, error, params)
          callable = handler.is_a?(Proc) ? handler : method(handler)
          case callable.arity
          when 0 then callable.call
          when 1, -1 then callable.call(error)
          else callable.call(error, params)
          end
        end

        # Sets a wall-clock limit for one call; exceeding it raises
        # {ToolTimeoutError} (rescuable with +rescue_from+). Uses Ruby's
        # +Timeout+, which interrupts the handler wherever it is, so keep
        # handlers that hold locks or open transactions without one.
        #
        # @param seconds [Numeric, nil]
        # @return [Numeric, nil]
        def timeout(seconds = nil)
          @timeout = seconds unless seconds.nil?
          @timeout
        end

        # Marks the tool as safe to repeat with the same input (Rust
        # +ToolSpec::idempotent+). Off by default.
        #
        # @param yes [Boolean]
        # @return [Boolean]
        def idempotent(yes = true) # rubocop:disable Style/OptionalBooleanParameter
          @idempotent = yes ? true : false
        end

        # @return [Boolean]
        def idempotent? = @idempotent

        # Marks each call as a paid submission (Rust +ToolSpec::billable+).
        #
        # @param yes [Boolean]
        # @return [Boolean]
        def billable(yes = true) # rubocop:disable Style/OptionalBooleanParameter
          @billable = yes ? true : false
        end

        # @return [Boolean]
        def billable? = @billable

        # Marks the tool to run on its own: when a reply's calls run
        # concurrently (+concurrency: :threads+ on a +Chat+ or {Loop}), the
        # calls before this one finish first and the ones after it wait
        # for it. For tools that change shared state (a file, a repo, a
        # database) and must not overlap another call. Off by default.
        #
        # @param yes [Boolean]
        # @return [Boolean]
        def exclusive(yes = true) # rubocop:disable Style/OptionalBooleanParameter
          @exclusive = yes ? true : false
        end

        # @return [Boolean]
        def exclusive? = @exclusive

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

        # The data half of the tool.
        #
        # @return [Spec]
        def spec
          Spec.new(name: @name, description: @description, parameters: @input_schema ? [] : parameters,
                   input_schema: @input_schema, effect: @effect,
                   timeout_ms: @timeout && (@timeout * 1000).round,
                   idempotent: @idempotent, billable: @billable, exclusive: @exclusive)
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

        # Calls the tool for a model: returns an {Outcome} and never raises
        # for bad input or the tool's own errors (see {Executor.outcome}).
        # +Cosmos::Llm::Chat+ and {Loop} use this.
        #
        # @param input [Hash] the call's input
        # @param call [Object, nil] the call being answered (a
        #   {Loop::ToolCall}), passed to a handler that takes +tool_call:+
        # @return [Outcome]
        def call_outcome(input = {}, call = nil)
          Executor.outcome(self, input, call: call)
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
            parameters: parameters.map(&:to_h),
            has_handler: !@handler.nil?
          }
          h[:effect] = @effect if @effect
          h
        end

        # Returns a string representation of the tool.
        #
        # @return [String] String representation
        def to_s
          "#<Tool:#{@name} params=#{parameters.length}>"
        end

        # Inspects the tool.
        #
        # @return [String] Detailed string representation
        def inspect
          "#<#{self.class.name}:0x#{object_id.to_s(16)} @name=#{@name.inspect} @parameters=#{parameters.inspect}>"
        end

        private

        # Parameters implied by the handler's keywords.
        #
        # @return [Array<Parameter>]
        def inferred_parameters
          @handler ? HandlerSignature.new(@handler).inferred_parameters : []
        end

        # Converts a parameter type to JSON schema type.
        #
        # @param type [Symbol] The parameter type
        # @return [String] The JSON schema type
        # @raise [ArgumentError] If type is unknown
        def json_schema_type(type)
          Schemas.json_schema_type(type)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
