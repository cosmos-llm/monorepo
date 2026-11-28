# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      # A tool written as a class. The class macros are the {Definition} DSL;
      # an instance is a {Definition}, so it registers, renders schemas and
      # runs like one, and a +Registry+, {Loop} or +Cosmos::Llm::Chat+ takes
      # the class itself too.
      #
      # - **Name.** The class name, underscored, with a trailing +_tool+
      #   removed (+WeatherLookupTool+ is +weather_lookup+). +tool_name+ sets
      #   it. +namespace "geo"+ prefixes it (+geo_weather_lookup+), since the
      #   APIs have no namespaces.
      # - **Parameters.** Declared with the {ParameterDSL} macros or
      #   +parameters(json_schema)+; with neither, inferred from +execute+'s
      #   keywords (see {HandlerSignature}).
      # - **Running.** +execute+ gets the input as keywords (or as one Hash if
      #   it takes a positional argument). Declare +tool_call:+ to receive the
      #   call. Return a String, a Hash, content blocks or an {Outcome}.
      # - **Errors.** +rescue_from Err, with: :method+ turns an error into the
      #   result the model sees, sent with +is_error+.
      # - **Progress.** {#progress} reports from inside +execute+; the loop
      #   emits it as +:tool_progress+.
      # - **People.** +requires_approval+ (or +approval { |input| ... }+)
      #   makes a +Chat+ ask before a call runs; {#ask} and {#confirm} ask
      #   from inside +execute+; returning a {Task} and defining
      #   +resume(task, **input)+ finishes a call later.
      #
      # Subclasses inherit their parent's settings. One instance serves every
      # call made through a registry it is registered in, so keep per-call
      # state in locals. A subclass that defines +initialize+ must call
      # +super()+.
      #
      # @example
      #   class Weather < Cosmos::Llm::Tool::Base
      #     description 'Current weather for a city'
      #     effect :read_only
      #     idempotent
      #     timeout 10
      #     string :city, required: true, description: 'City name'
      #     string :units, enum: %w[c f], default: 'c'
      #
      #     rescue_from Net::OpenTimeout, with: :unavailable
      #
      #     def execute(city:, units:)
      #       progress "looking up #{city}"
      #       WeatherApi.current(city, units)
      #     end
      #
      #     private
      #
      #     def unavailable(error) = { error: "weather service unavailable (#{error.message}), try later" }
      #   end
      #
      #   Weather.to_anthropic_schema[:name] # => "weather"
      #   Loop.run(client: client, tools: [Weather], user: 'Weather in Oslo?')
      # @example Schema inferred from keywords
      #   class Greet < Cosmos::Llm::Tool::Base
      #     description 'Greets someone'
      #     def execute(name:, greeting: 'Hello') = "#{greeting}, #{name}!"
      #   end
      #   Greet.spec.parameters.map(&:name) # => [:name, :greeting]
      class Base < Definition
        class << self
          include ParameterDSL

          # The tool name, or sets it.
          #
          # @param value [String, Symbol, nil]
          # @return [String]
          # @raise [ArgumentError] for an anonymous class with no name set
          def tool_name(value = nil)
            unless value.nil?
              tool_config[:tool_name] = value.to_s
              return changed!(value.to_s)
            end
            tool_config[:tool_name] || derived_name
          end

          # The namespace folded into the name, or sets it (nil removes it).
          #
          # @return [String, nil]
          def namespace(value = (getter = true))
            return tool_config[:namespace] if getter

            changed!(tool_config[:namespace] = value&.to_s)
          end

          # The name the model sees: +namespace_tool_name+, or the tool name.
          #
          # @return [String]
          def qualified_name
            namespace ? "#{namespace}_#{tool_name}" : tool_name
          end

          # @param text [String, nil]
          # @return [String]
          def description(text = nil)
            return tool_config[:description] if text.nil?

            changed!(tool_config[:description] = text.to_s)
          end

          # @api private
          def add_parameter(param)
            tool_config[:parameters] << param
            changed!(param)
          end

          # Sets a raw JSON Schema, or evaluates parameter macros in a block.
          #
          # @return [Array<Parameter>] the declared parameters
          def parameters(schema = nil, &)
            changed!(tool_config[:input_schema] = schema) if schema
            instance_eval(&) if block_given?
            tool_config[:parameters]
          end

          # @see Definition#effect
          def effect(value = nil, &block)
            tool_config[:effect] = Tool.effect(value) unless value.nil?
            tool_config[:effect_fn] = block if block
            changed!(tool_config[:effect])
          end

          # @see Definition#rescue_from
          def rescue_from(*classes, with: nil, &block)
            handler = with || block
            raise ArgumentError, 'rescue_from needs with: or a block' unless handler
            raise ArgumentError, 'rescue_from needs at least one exception class' if classes.empty?

            tool_config[:rescues] << [classes, handler]
            changed!(nil)
          end

          # @see Definition#timeout
          def timeout(seconds = nil)
            return tool_config[:timeout] if seconds.nil?

            changed!(tool_config[:timeout] = seconds)
          end

          # @see Definition#idempotent
          def idempotent(yes = true) # rubocop:disable Style/OptionalBooleanParameter
            changed!(tool_config[:idempotent] = yes ? true : false)
          end

          # @see Definition#billable
          def billable(yes = true) # rubocop:disable Style/OptionalBooleanParameter
            changed!(tool_config[:billable] = yes ? true : false)
          end

          # @see Definition#exclusive
          def exclusive(yes = true) # rubocop:disable Style/OptionalBooleanParameter
            changed!(tool_config[:exclusive] = yes ? true : false)
          end

          # @see Definition#exclusive?
          def exclusive? = tool.exclusive?

          # @see Approvals#approval
          def approval(policy = nil, &block)
            policy = block if block
            changed!(tool_config[:approval] = Tool.approval(policy)) unless policy.nil?
            tool_config[:approval] || :never
          end

          # @see Approvals#requires_approval
          def requires_approval(yes = true, &) # rubocop:disable Style/OptionalBooleanParameter
            approval(block_given? ? nil : yes, &)
          end

          # @see Approvals#single_use_approval
          def single_use_approval(yes = true, &block) # rubocop:disable Style/OptionalBooleanParameter
            changed!(tool_config[:single_use] = block || (yes ? true : false))
          end

          # @see Approvals#approval_single_use?
          def approval_single_use?(input = {}) = tool.approval_single_use?(input)

          # @see Approvals#preview
          def preview(&block) = changed!(tool_config[:preview_fn] = block)

          # @see Approvals#hints
          def hints(&block) = changed!(tool_config[:hints_fn] = block)

          # @see Approvals#approval_required?
          def approval_required?(input = {}, call = nil) = tool.approval_required?(input, call)

          # @see Approvals#approval_preview
          def approval_preview(input = {}) = tool.approval_preview(input)

          # @see Approvals#approval_hints
          def approval_hints(input = {}) = tool.approval_hints(input)

          # @see Approvals#resume_outcome
          def resume_outcome(task, input = {}, call = nil) = tool.resume_outcome(task, input, call)

          # A shared instance, for using the class where a tool is expected.
          #
          # @return [Base]
          def tool
            @tool ||= new
          end

          # @return [Spec]
          def spec = tool.spec

          # @return [Hash]
          def to_openai_schema = tool.to_openai_schema

          # @return [Hash]
          def to_anthropic_schema = tool.to_anthropic_schema

          # @return [Hash]
          def to_json_schema = tool.to_json_schema

          # @see Definition#call
          def call(params = {}) = tool.call(params)

          # @see Definition#call_outcome
          def call_outcome(input = {}, call = nil) = tool.call_outcome(input, call)

          # @see Definition#call_effect
          def call_effect(input = {}) = tool.call_effect(input)

          # @api private
          def tool_config
            @tool_config ||= { parameters: [], rescues: [], description: '', idempotent: false, billable: false }
          end

          # @api private
          def inherited(subclass)
            super
            config = tool_config.dup
            config[:parameters] = config[:parameters].dup
            config[:rescues] = config[:rescues].dup
            config.delete(:tool_name)
            subclass.instance_variable_set(:@tool_config, config)
          end

          private

          def changed!(value)
            @tool = nil
            value
          end

          def derived_name
            raise ArgumentError, 'an anonymous tool class needs tool_name' if name.nil?

            base = name.split('::').last
            base.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
                .delete_suffix('_tool')
          end
        end

        # Builds the tool from the class's settings.
        def initialize
          config = self.class.tool_config
          super(self.class.qualified_name)
          @description = config[:description]
          config[:parameters].each { |param| add_parameter(param) }
          self.input_schema = config[:input_schema] if config[:input_schema]
          @effect = config[:effect]
          @effect_fn = config[:effect_fn]
          @rescues = config[:rescues].dup
          @timeout = config[:timeout]
          @idempotent = config[:idempotent]
          @billable = config[:billable]
          @exclusive = config[:exclusive] ? true : false
          @approval = config[:approval]
          @single_use = config[:single_use]
          @preview_fn = config[:preview_fn]
          @hints_fn = config[:hints_fn]
          @handler = method(:execute) if self.class.instance_method(:execute).owner != Definition
          @resume_handler = method(:resume) if self.class.instance_method(:resume).owner != Approvals
        end

        # Asks the person (see {Tool.ask}); the call runs again from the top
        # once they answer, so ask before you act.
        #
        # @return [Object, nil]
        def ask(prompt, **) = Tool.ask(prompt, **)

        # A yes/no {#ask}.
        #
        # @return [Boolean, nil]
        def confirm(prompt, **) = Tool.confirm(prompt, **)

        # Ends the turn with +result+ (see {Tool.halt}); return it from
        # +execute+.
        #
        # @return [Halt]
        def halt(result = '') = Tool.halt(result)

        # Reports progress from inside +execute+ (see {Tool.progress}).
        #
        # @param message [String]
        # @param value [Numeric, nil]
        # @param total [Numeric, nil]
        # @return [nil]
        def progress(message, value: nil, total: nil)
          Tool.progress(message, value: value, total: total)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
