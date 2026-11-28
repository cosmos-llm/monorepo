# frozen_string_literal: true

module Cosmos
  module Llm
    class Agent
      # The class macros of an {Agent}. Each one stores a setting on the
      # class; {Agent#initialize} applies them to a new {Chat}.
      #
      # **Lazy values.** A macro takes a literal, or a block (or a lambda)
      # that runs on each new agent with +instance_exec+, so the agent's
      # {#inputs} and its methods are in scope:
      #
      #   inputs :customer
      #   instructions { "You help #{customer.name}." }
      #   tools { [LookupOrder.new(customer), SearchDocs] }
      #
      # **Inheritance.** A subclass starts with a copy of its parent's
      # settings, so setting one on a child never changes the parent.
      #
      # Called with no arguments, a macro returns what is stored.
      module Macros
        # Marks "no value given" for the macros.
        UNSET = Object.new.freeze
        private_constant :UNSET

        # Settings that map one-to-one onto a {Chat} +with_*+ setter, or a
        # field of their own.
        SIMPLE = %i[description provider instructions temperature max_tokens top_p stop tool_choice max_steps].freeze

        SIMPLE.each do |setting|
          define_method(setting) do |value = UNSET, &block|
            return agent_config[setting] if value.equal?(UNSET) && block.nil?

            agent_config[setting] = block || value
          end
        end

        # @!method description(text = nil, &block)
        #   What the agent is for: its tool description when it is used as a tool.
        # @!method provider(slug = nil, &block)
        # @!method instructions(text = nil, &block)
        #   The system prompt ({Chat#with_instructions}).
        # @!method temperature(value = nil, &block)
        # @!method max_tokens(value = nil, &block)
        # @!method top_p(value = nil, &block)
        # @!method stop(sequences = nil, &block)
        # @!method tool_choice(choice = nil, &block)
        # @!method max_steps(count = nil, &block)
        #   Requests one {Chat#complete} may make ({Chat#max_steps}).

        # The agent's name, used for its spec and its tool. Defaults to the
        # class name without its namespace, in snake case
        # (+Billing::ResearchAgent+ is +research_agent+), as {Tool::Base}
        # names a class tool.
        #
        # @param value [String, Symbol, nil]
        # @return [String]
        def agent_name(value = UNSET)
          return agent_config[:agent_name] = value.to_s unless value.equal?(UNSET)

          agent_config[:agent_name] || derived_agent_name
        end

        # Declares the inputs an agent is built with: +new(customer: c)+.
        # Each becomes a reader, so lazy blocks can use it. Every declared
        # input must be given.
        #
        # @param names [Array<Symbol>]
        # @return [Array<Symbol>]
        # @raise [ArgumentError] for a name the agent already answers
        def inputs(*names)
          return agent_config[:inputs] if names.empty?

          names = names.flatten.map(&:to_sym)
          clash = names.find { |n| Agent.method_defined?(n) }
          raise ArgumentError, "an input cannot be named #{clash}: the agent already has that method" if clash

          names.each { |n| define_method(n) { @inputs[n] } }
          agent_config[:inputs] = (agent_config[:inputs] + names).uniq.freeze
        end

        # The model, and optionally its provider.
        #
        # @param id [String, nil]
        # @param provider [Symbol, String, nil] shorthand for {#provider}
        # @return [String, Proc, nil]
        def model(id = UNSET, provider: nil, &block)
          return agent_config[:model] if id.equal?(UNSET) && block.nil?

          agent_config[:provider] = provider if provider
          agent_config[:model] = block || id
        end

        # The tools to offer, replacing any declared before: tool objects,
        # {Tool::Base} classes, schema hashes, or names looked up in
        # {#tool_registry}. A block gives them per instance.
        #
        # @param list [Array]
        # @return [Array, Proc]
        def tools(*list, &block)
          return agent_config[:tools] if list.empty? && block.nil?

          agent_config[:tools] = block || list.flatten.freeze
        end

        # Where tool names given to {#tools} are looked up; the global
        # {Tool.global_registry} by default.
        #
        # @param registry [Tool::Registry, nil]
        # @return [Tool::Registry]
        def tool_registry(registry = UNSET)
          return agent_config[:tool_registry] = registry unless registry.equal?(UNSET)

          agent_config[:tool_registry] || Tool.global_registry
        end

        # Replies must match a JSON Schema ({Chat#with_schema}).
        #
        # @param schema [Object] anything {ResponseSchema.coerce} takes
        # @param name [String, nil]
        # @param strict [Boolean, nil]
        # @return [ResponseSchema, Proc, nil]
        def schema(schema = UNSET, name: nil, strict: nil, &block)
          return agent_config[:schema] if schema.equal?(UNSET) && block.nil?

          agent_config[:schema] = block || ResponseSchema.coerce(schema, name: name, strict: strict)
        end

        # Reasoning ({Chat#with_thinking}): +thinking+, +thinking(effort: :high)+,
        # +thinking(4096)+, +thinking(false)+.
        #
        # @return [Reasoning, Proc, nil]
        def thinking(setting = :default, split_think_tags: nil, **options, &block)
          agent_config[:split_think_tags] = split_think_tags unless split_think_tags.nil?
          agent_config[:thinking] = block || Reasoning.coerce(options.empty? ? setting : options)
        end

        # Prompt caching ({Chat#with_caching}); +caching(false)+ turns it off.
        #
        # @return [CachePolicy, nil]
        def caching(enabled = :on, ttl: nil, key: nil)
          agent_config[:caching] = enabled == false ? nil : CachePolicy.new(ttl: ttl, key: key)
        end

        # Provider fields sent verbatim, merged into those declared before.
        #
        # @param params [Hash]
        # @return [Hash]
        def params(**params)
          return agent_config[:params] if params.empty?

          agent_config[:params] = agent_config[:params].merge(JSON.parse(JSON.generate(params))).freeze
        end

        # The approval policy ({Chat#with_approval_policy}): a callable, a
        # block (run on the agent with each {ApprovalRequest}; it is the
        # policy, not a lazy value), or +mode:+ for a {Tool::ApprovalPolicy}
        # by mode (+:read_only+, +:ask+, +:full_auto+).
        #
        # @param policy [#call, nil]
        # @param mode [Symbol, String, nil]
        # @return [Object]
        def approval_policy(policy = nil, mode: nil, &block)
          if mode
            agent_config[:mode] = AgentSpec.mode(mode)
            agent_config[:approval_policy] = nil
          elsif policy || block
            agent_config[:approval_policy] = policy || block
            agent_config[:mode] = nil
          end
          agent_config[:approval_policy] || agent_config[:mode]
        end

        # Agent Skills, through +Cosmos::Llm::Tool::Preset.with_skills+
        # (cosmos-llm-tool-preset): a +Context::SkillSet+, or a block that
        # gives one.
        #
        # @param set [Object, nil]
        # @param only [Array<String>, nil]
        # @return [Object]
        def skills(set = UNSET, only: nil, &block)
          return agent_config[:skills] if set.equal?(UNSET) && block.nil?

          agent_config[:skills] = { set: block || set, only: only }.freeze
        end

        # A hook on every request body ({Chat#before_request}); the block
        # runs on the agent, with the body.
        #
        # @yield [Hash] the body
        # @return [Proc, nil]
        def before_request(&block)
          agent_config[:before_request] = block if block
          agent_config[:before_request]
        end

        # Runs a block on each new agent with its chat, after every other
        # setting: for anything the macros do not cover.
        #
        # @yield [Chat]
        # @return [Array<Proc>]
        def configure(&block)
          agent_config[:configure] = [*agent_config[:configure], block].freeze if block
          agent_config[:configure]
        end

        # Runs before each tool call the chat makes, with the call.
        # +if:+ / +unless:+ take a method name or a block.
        #
        # @return [void]
        def before_tool_call(callable = nil, if: nil, unless: nil, &block)
          add_callback(:before, callable || block, binding.local_variable_get(:if), binding.local_variable_get(:unless))
        end

        # Runs after each tool call, with the call and its result (what the
        # tool returned, an {Tool::Outcome} for most tools).
        #
        # @return [void]
        def after_tool_call(callable = nil, if: nil, unless: nil, &block)
          add_callback(:after, callable || block, binding.local_variable_get(:if), binding.local_variable_get(:unless))
        end

        # Runs around each tool call, with the call and a proc that runs it
        # (and returns its result); what the block returns is the result.
        #
        # @return [void]
        def around_tool_call(callable = nil, if: nil, unless: nil, &block)
          add_callback(:around, callable || block, binding.local_variable_get(:if), binding.local_variable_get(:unless))
        end

        # Handles errors raised by the loop verbs ({Agent#ask}, {Agent#complete},
        # {Agent#step}, {Agent#generate}, {Agent#run_tools},
        # {Agent#ask_later}). The handler (a method name, a proc or the
        # block) runs on the agent with the error; its value is the verb's.
        # The last matching declaration wins.
        #
        # @param classes [Array<Class>]
        # @param with [Symbol, Proc, nil]
        # @return [void]
        def rescue_from(*classes, with: nil, &block)
          handler = with || block
          raise ArgumentError, 'rescue_from needs with: or a block' unless handler
          raise ArgumentError, 'rescue_from needs at least one exception class' if classes.empty?

          agent_config[:rescues] = [*agent_config[:rescues], [classes, handler]].freeze
        end

        # @api private
        def rescue_handler_for(error)
          agent_config[:rescues].reverse_each do |classes, handler|
            return handler if classes.any? { |klass| error.is_a?(klass) }
          end
          nil
        end

        # @api private
        def agent_config
          @agent_config ||= { inputs: [].freeze, params: {}.freeze, callbacks: [].freeze, rescues: [].freeze,
                              configure: [].freeze }
        end

        # @api private
        def inherited(subclass)
          super
          config = agent_config.dup
          config.delete(:agent_name)
          subclass.instance_variable_set(:@agent_config, config)
        end

        private

        def add_callback(kind, callable, if_cond, unless_cond)
          raise ArgumentError, "#{kind}_tool_call needs a block or a callable" unless callable

          callback = ToolHooks::Callback.new(kind: kind, run: callable, if_cond: if_cond, unless_cond: unless_cond)
          agent_config[:callbacks] = [*agent_config[:callbacks], callback].freeze
        end

        def derived_agent_name
          raise ArgumentError, 'an anonymous agent class needs agent_name' if name.nil?

          name.split('::').last.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
