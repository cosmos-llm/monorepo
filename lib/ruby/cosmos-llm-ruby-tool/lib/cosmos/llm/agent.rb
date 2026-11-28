# frozen_string_literal: true

require 'json'
require 'cosmos/llm'
require 'cosmos/llm/agent_spec'

module Cosmos
  module Llm
    # A named, reusable agent configuration over a {Chat}.
    #
    # The class macros ({Agent::Macros}) mirror the chat's +with_*+ setters:
    # model and provider, instructions, tools, schema, thinking, caching,
    # params, approval policy, skills, +max_steps+, +before_request+, plus
    # tool-call callbacks and +rescue_from+. A setting can be a literal or a
    # block run on each new agent, with its {#inputs} in scope. Subclasses
    # inherit settings and can change them without touching the parent.
    #
    # An instance builds its {Chat} and passes the whole chat API through
    # to it: {#ask}, {#complete}, {#step}, {#messages}, {#usage},
    # {#pending_questions}, {#to_h}, ... A chat method that returns the chat
    # returns the agent instead, so calls chain.
    #
    # The same agent can be written as data, an {AgentSpec}, and loaded
    # from a JSON or markdown file ({.load}); {.to_spec} goes the other way.
    #
    # An agent class is also a tool ({AsTool}, {.to_tool}): a subagent that
    # another chat or agent hands a task to, whose usage rolls up into the
    # caller's ({Chat#inherited_usage}).
    #
    # @example
    #   class SupportAgent < Cosmos::Llm::Agent
    #     inputs :customer
    #     model 'gpt-4o', provider: :openai
    #     instructions { "You help #{customer.name}. Be brief." }
    #     tools { [LookupOrder.new(customer), SearchDocs] }
    #     thinking effort: :low
    #     rescue_from(Cosmos::Llm::RateLimitError) { |e| Cosmos::Llm::Message.assistant('Busy, try later.') }
    #   end
    #
    #   agent = SupportAgent.new(customer: customer)
    #   agent.ask('Where is R-1042?').text
    #   saved = agent.to_json                       # the chat, as data
    #   SupportAgent.new(customer: customer, state: JSON.parse(saved)).ask('And R-1043?')
    #
    # @example From a file
    #   Explorer = Cosmos::Llm::Agent.load('agents/explore.md', tools: registry)
    #   Explorer.new.ask('Where is the config parsed?')
    class Agent
      require 'cosmos/llm/agent/macros'
      require 'cosmos/llm/agent/tool_hooks'
      require 'cosmos/llm/agent/specs'
      require 'cosmos/llm/agent/subagent_tool'
      require 'cosmos/llm/agent/as_tool'

      extend Macros
      extend Specs
      extend AsTool

      # The chat verbs {rescue_from} covers.
      VERBS = %i[ask ask_later complete step generate run_tools].freeze

      # @return [Chat] the chat the agent drives
      attr_reader :chat

      # @return [Hash{Symbol => Object}] the declared inputs, as given
      attr_reader :inputs

      class << self
        # The chat a new agent would drive, configured.
        #
        # @param options [Hash] as for {#initialize}
        # @return [Chat]
        def chat(**) = new(**).chat
      end

      # @param chat [Chat, nil] a chat to configure, used as given
      # @param state [Hash, ChatState, nil] a chat saved with {#to_h} to
      #   continue; its model and history are kept, the agent's other
      #   settings applied again
      # @param client [Client, nil] the client for a new chat; one is built
      #   from the agent's provider otherwise
      # @param inputs [Hash] the declared {Macros#inputs}
      # @raise [ArgumentError] for a missing or unknown input
      def initialize(chat: nil, state: nil, client: nil, **inputs)
        @inputs = check_inputs(inputs).freeze
        @chat = chat || new_chat(state, client)
        configure_chat(fresh: chat.nil? && state.nil?)
      end

      VERBS.each do |verb|
        define_method(verb) do |*args, **options, &block|
          passed(@chat.public_send(verb, *args, **options, &block))
        rescue StandardError => e
          handler = self.class.rescue_handler_for(e)
          raise unless handler

          ToolHooks.invoke(self, handler, e)
        end
      end

      # @return [String] the {Macros#agent_name}
      def agent_name = self.class.agent_name

      # @return [Hash] the chat's {ChatState#to_h}
      def to_h = @chat.to_h

      # @return [String]
      def to_json(*) = @chat.to_json(*)

      # The rest of the chat API.
      def method_missing(name, ...)
        return super unless @chat.respond_to?(name)

        passed(@chat.public_send(name, ...))
      end

      # @return [Boolean]
      def respond_to_missing?(name, include_private = false) = @chat.respond_to?(name) || super

      private

      def passed(value) = value.equal?(@chat) ? self : value

      def check_inputs(given)
        declared = self.class.inputs
        unknown = given.keys.map(&:to_sym) - declared
        raise ArgumentError, "#{self.class.agent_name} has no input #{unknown.first}" unless unknown.empty?

        missing = declared - given.keys.map(&:to_sym)
        raise ArgumentError, "#{self.class.agent_name} needs input #{missing.first}" unless missing.empty?

        given.transform_keys(&:to_sym)
      end

      def setting(key)
        value = self.class.agent_config[key]
        value.is_a?(Proc) ? instance_exec(&value) : value
      end

      def new_chat(state, client)
        return Chat.new(state: state.is_a?(Hash) ? ChatState.from_h(state) : state, client: client) if state

        Chat.new(client: client, provider: client ? nil : setting(:provider), model: setting(:model))
      end

      # Applies every setting to the chat. A restored chat keeps the model
      # it was saved with.
      def configure_chat(fresh:)
        apply_model if fresh
        apply_settings
        apply_tools
        apply_hooks
        self.class.agent_config[:configure].each { |block| instance_exec(@chat, &block) }
      end

      def apply_model
        model = setting(:model)
        provider = setting(:provider)
        return unless model && model != @chat.model

        @chat.with_model(model, provider: provider)
      end

      def apply_settings
        { instructions: :with_instructions, temperature: :with_temperature, max_tokens: :with_max_tokens,
          top_p: :with_top_p, stop: :with_stop, tool_choice: :with_tool_choice }.each do |key, setter|
          value = setting(key)
          @chat.public_send(setter, value) unless value.nil?
        end
        apply_request_shape
        @chat.max_steps = setting(:max_steps) if setting(:max_steps)
        policy = approval_policy
        @chat.with_approval_policy(policy) if policy
      end

      def apply_request_shape
        config = self.class.agent_config
        params = config[:params]
        @chat.with_params(**params.transform_keys(&:to_sym)) unless params.empty?
        schema = setting(:schema)
        @chat.with_schema(schema) if schema
        apply_thinking(config)
        caching = config[:caching]
        @chat.with_caching(ttl: caching.ttl, key: caching.key) if caching
      end

      def apply_thinking(config)
        return unless config.key?(:thinking) || config.key?(:split_think_tags)

        @chat.with_thinking(setting(:thinking), split_think_tags: config[:split_think_tags])
      end

      def approval_policy
        mode = self.class.agent_config[:mode]
        return Tool::ApprovalPolicy.new(mode: mode) if mode

        policy = self.class.agent_config[:approval_policy]
        policy.is_a?(Proc) ? ->(request) { instance_exec(request, &policy) } : policy
      end

      def apply_tools
        list = setting(:tools)
        tools = Array(list).flatten.map { |tool| resolve_tool(tool) }
        callbacks = self.class.agent_config[:callbacks]
        tools = tools.map { |tool| hooked(tool, callbacks) } unless callbacks.empty?
        @chat.with_tools(*tools) unless tools.empty?
        apply_skills
      end

      def hooked(tool, callbacks)
        tool.is_a?(Hash) || !tool.respond_to?(:call) ? tool : ToolHooks::Wrapped.new(tool, self, callbacks)
      end

      # A tool as the chat takes it: names are looked up in the registry,
      # {Tool::Base} classes and agents become their tools.
      def resolve_tool(tool)
        case tool
        when String, Symbol
          self.class.tool_registry.get(tool.to_s) || raise(ArgumentError, "#{agent_name}: no tool named #{tool}")
        when Class
          tool.respond_to?(:to_tool) ? tool.to_tool : Tool.coerce(tool)
        else tool
        end
      end

      def apply_skills
        config = self.class.agent_config[:skills]
        return unless config

        set = config[:set].is_a?(Proc) ? instance_exec(&config[:set]) : config[:set]
        unless defined?(Tool::Preset) && Tool::Preset.respond_to?(:with_skills)
          raise ConfigurationError,
                "#{agent_name}: skills need cosmos-llm-tool-preset (require 'cosmos/llm/tool/preset')"
        end

        Tool::Preset.with_skills(@chat, set, only: config[:only])
      end

      def apply_hooks
        hook = self.class.agent_config[:before_request]
        @chat.before_request { |body| instance_exec(body, &hook) } if hook
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
