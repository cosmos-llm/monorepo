# frozen_string_literal: true

require 'json'
require 'timeout'
require 'cosmos/llm/human_input'

module Cosmos
  module Llm
    module Tool
      # Handles execution of tools with parameter validation and error handling.
      #
      # This class manages the execution lifecycle of tools, including parameter
      # validation, default value application, the tool's timeout, its
      # +rescue_from+ handlers, and error handling.
      #
      # Two entry points:
      #
      # - {.execute} returns what the handler returned and raises on bad
      #   input ({ValidationError}) or a failure no handler rescued
      #   ({ExecutionError}). {Definition#call} uses it.
      # - {.outcome} never raises for the tool's own failures: it returns an
      #   {Outcome}, with bad input and exceptions as structured
      #   +{"error": ...}+ results marked +is_error+. The loop and +Chat+ use
      #   it, so the model reads the failure and can try again.
      #
      # @see Definition
      module Executor
        # Executes a tool with the given parameters.
        #
        # @param tool [Definition] The tool to execute
        # @param params [Hash] The parameter values
        # @param call [Object, nil] the call being answered, for a handler
        #   that takes +tool_call:+
        # @return [Object] The result of the tool execution (a +rescue_from+
        #   handler's value when one rescued the error)
        # @raise [NoHandlerError] If the tool has no execution handler
        # @raise [ValidationError] If parameter validation fails
        # @raise [ExecutionError] If the tool execution fails
        # @example Execute a tool
        #   result = Executor.execute(tool, name: 'Alice')
        def self.execute(tool, params = {}, call: nil)
          invoke(tool, params, call).first
        end

        # Runs a tool for a model: never raises for the tool's own failures.
        #
        # A value a +rescue_from+ handler returned is an error outcome unless
        # the handler returned an {Outcome} itself.
        #
        # @param tool [Definition]
        # @param params [Hash]
        # @param call [Object, nil]
        # A {Cosmos::Llm::ToolTask} the tool returns is passed back as it
        # is, for a +Chat+ to wait on; a {Halt} comes back holding its
        # result as an {Outcome}.
        #
        # @return [Outcome, Cosmos::Llm::ToolTask, Halt]
        def self.outcome(tool, params = {}, call: nil, &run)
          value, rescued = invoke(tool, params, call, &run)
          return value if value.is_a?(Cosmos::Llm::ToolTask)
          return Halt.new(content: Outcome.from(value.content)) if value.is_a?(Halt)

          rescued && !value.is_a?(Outcome) ? Outcome.from(value, is_error: true) : Outcome.from(value)
        rescue ValidationError => e
          Outcome.error('error' => "Invalid tool arguments: #{e.message}")
        rescue ExecutionError => e
          Outcome.raised(e.cause || e)
        rescue Tool::Error => e
          Outcome.raised(e)
        end

        # Validates, runs the handler under the timeout, and applies
        # +rescue_from+. Returns the value and whether a handler rescued it.
        # A block runs instead of the handler (a +resume+), given the
        # validated input. A question the tool asks
        # (+Cosmos::Llm::InputRequiredError+) is not a failure: it passes
        # through untouched, so a +Chat+ can pause the call. Nor is a cancel
        # (+Cosmos::Llm::CancelledError+), which the run handles.
        #
        # @api private
        def self.invoke(tool, params, call, &run)
          raise NoHandlerError, "Tool '#{tool.name}' has no execution handler" unless tool.handler || run

          params = normalize_params(params || {})
          begin
            validated = validate_and_apply_defaults(tool, params)
            run ||= ->(input) { HandlerSignature.new(tool.handler).call(input, call) }
            [with_timeout(tool) { run.call(validated) }, false]
          rescue Cosmos::Llm::InputRequiredError, Cosmos::Llm::CancelledError
            raise
          rescue StandardError => e
            rescuer = tool.rescue_handler_for(e)
            raise_unrescued(tool, e) unless rescuer
            [tool.run_rescue(rescuer, e, params), true]
          end
        end

        # @api private
        def self.raise_unrescued(tool, error)
          raise error if error.is_a?(ValidationError)

          raise ExecutionError, "Error executing tool '#{tool.name}': #{error.message}"
        end
        private_class_method :raise_unrescued

        # Runs the block under the tool's timeout, when it has one.
        #
        # @api private
        def self.with_timeout(tool, &)
          seconds = tool.timeout
          return yield unless seconds

          Timeout.timeout(seconds, ToolTimeoutError, "Tool '#{tool.name}' timed out after #{seconds}s", &)
        end

        # Normalizes parameter keys to symbols.
        #
        # @param params [Hash] The parameters to normalize
        # @return [Hash] Normalized parameters
        def self.normalize_params(params)
          (params || {}).transform_keys(&:to_sym)
        end

        # Validates parameters and applies default values.
        #
        # A tool given a raw JSON Schema is checked against it with
        # {SchemaCheck}, and every field is kept; otherwise each declared (or
        # inferred) parameter checks its own value and unknown fields are
        # dropped.
        #
        # @param tool [Definition] The tool definition
        # @param params [Hash] The parameter values
        # @return [Hash] Validated parameters with defaults applied
        # @raise [ValidationError] If validation fails
        def self.validate_and_apply_defaults(tool, params)
          return validate_raw(tool.input_schema, params) if tool.input_schema

          result = {}

          tool.parameters.each do |param|
            value = params[param.name]

            # Apply default if no value provided
            value = param.default if value.nil? && !param.default.nil?

            # Validate the parameter
            param.validate(value)

            # Only include non-nil values
            result[param.name] = value unless value.nil?
          end

          result
        end

        # @api private
        def self.validate_raw(schema, params)
          properties = schema['properties'] || {}
          result = params.dup
          properties.each do |name, sub|
            key = name.to_sym
            result[key] = sub['default'] if result[key].nil? && sub.is_a?(Hash) && sub.key?('default')
          end
          problems = SchemaCheck.errors(schema, JSON.parse(JSON.generate(result)))
          raise ValidationError, problems.join('; ') unless problems.empty?

          result
        end
        private_class_method :validate_raw
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
