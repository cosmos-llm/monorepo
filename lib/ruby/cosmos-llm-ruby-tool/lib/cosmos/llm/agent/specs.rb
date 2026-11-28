# frozen_string_literal: true

module Cosmos
  module Llm
    class Agent
      # An {Agent} class to and from its data form, an {AgentSpec}.
      module Specs
        # Settings an {AgentSpec} cannot hold: behaviour, not data.
        BEHAVIOUR = %i[before_request skills configure callbacks rescues approval_policy].freeze

        # An agent class built from a spec: a subclass of +self+ (so a base
        # class can bring callbacks, +rescue_from+ or +configure+ blocks)
        # with the spec's settings.
        #
        # @param spec [AgentSpec, Hash]
        # @param tools [Tool::Registry, Array, nil] what the spec's tool
        #   names are looked up in, case-insensitively. A spec without
        #   +tools+ gets all of them.
        # @return [Class] a subclass of the receiver
        # @raise [ArgumentError] for a tool name not among +tools+
        def from_spec(spec, tools: nil)
          spec = AgentSpec.from_h(spec) if spec.is_a?(Hash)
          resolved = Specs.resolve_tools(spec, tools)
          Class.new(self).tap { |klass| Specs.apply(klass, spec, resolved) }
        end

        # The agent class one file defines ({AgentSpec.load}).
        #
        # @param path [String]
        # @param tools [Tool::Registry, Array, nil] as for {#from_spec}
        # @return [Class]
        # @raise [ArgumentError] when the file defines more or fewer than one
        def load(path, tools: nil)
          specs = AgentSpec.load(path)
          raise ArgumentError, "#{path} defines #{specs.size} agents; use load_all" unless specs.size == 1

          from_spec(specs.first, tools: tools)
        end

        # Every agent class a file defines, by name.
        #
        # @param path [String]
        # @param tools [Tool::Registry, Array, nil]
        # @return [Hash{String => Class}]
        def load_all(path, tools: nil)
          AgentSpec.load(path).to_h { |spec| [spec.name, from_spec(spec, tools: tools)] }
        end

        # The class as data. Tools become their names.
        #
        # @return [AgentSpec]
        # @raise [ArgumentError] when a setting is computed per instance (a
        #   block) or is behaviour ({BEHAVIOUR}), which a spec cannot hold
        def to_spec
          config = agent_config
          check_data_only!(config)
          AgentSpec.new(name: agent_name, description: config[:description] || '', tools: spec_tool_names(config),
                        model: config[:model], max_steps: config[:max_steps], prompt: config[:instructions] || '',
                        mode: config[:mode], provider: config[:provider], inputs: inputs.empty? ? nil : inputs,
                        temperature: config[:temperature], max_tokens: config[:max_tokens],
                        thinking: config[:thinking], schema: config[:schema], caching: config[:caching],
                        params: config[:params].empty? ? nil : config[:params])
        end

        # @api private
        def self.apply(klass, spec, tools)
          klass.agent_name(spec.name)
          klass.description(spec.description) unless spec.description.empty?
          klass.instructions(spec.prompt) unless spec.prompt.empty?
          klass.inputs(*spec.inputs) if spec.inputs
          { provider: spec.provider, model: spec.model, max_steps: spec.max_steps, temperature: spec.temperature,
            max_tokens: spec.max_tokens }.each { |key, value| klass.public_send(key, value) unless value.nil? }
          klass.agent_config[:thinking] = spec.thinking if spec.thinking
          klass.agent_config[:schema] = spec.schema if spec.schema
          klass.agent_config[:caching] = spec.caching if spec.caching
          klass.params(**spec.params.transform_keys(&:to_sym)) if spec.params
          klass.approval_policy(mode: spec.mode) if spec.mode
          klass.tools(*tools) unless tools.empty?
        end

        # @api private
        def self.resolve_tools(spec, tools)
          available = available_tools(tools)
          return available.values if spec.tools.nil?

          missing = spec.tools.reject { |name| available.key?(name.downcase) }
          unless missing.empty?
            raise ArgumentError, "agent #{spec.name}: no tool named #{missing.join(', ')} " \
                                 "(available: #{available.keys.join(', ')})"
          end

          spec.tools.map { |name| available.fetch(name.downcase) }
        end

        # @api private
        def self.available_tools(tools)
          list = tools.respond_to?(:all) ? tools.all : Array(tools)
          list.to_h { |tool| [Specs.tool_name(tool).downcase, tool] }
        end

        # @api private
        def self.tool_name(tool)
          return tool.agent_name if tool.respond_to?(:agent_name)

          ToolSchema.normalize(tool)['name']
        end

        private

        def check_data_only!(config)
          lazy = (Macros::SIMPLE + %i[model tools schema thinking]).select { |key| config[key].is_a?(Proc) }
          behaviour = BEHAVIOUR.reject do |key|
            config[key].nil? || (config[key].respond_to?(:empty?) && config[key].empty?)
          end
          problems = lazy.map { |key| "#{key} is a block" } + behaviour.map { |key| "#{key} is behaviour" }
          return if problems.empty?

          raise ArgumentError, "#{agent_name} cannot be written as an AgentSpec: #{problems.join(', ')}"
        end

        def spec_tool_names(config)
          list = config[:tools]
          return nil if list.nil?

          list.map { |tool| tool.is_a?(String) || tool.is_a?(Symbol) ? tool.to_s : Specs.tool_name(tool) }
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
