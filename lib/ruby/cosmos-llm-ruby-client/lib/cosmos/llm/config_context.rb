# frozen_string_literal: true

require 'cosmos/llm/errors'
require 'cosmos/llm/configuration'

module Cosmos
  # Configuration contexts: {Llm::ConfigContext} and {Llm.context}.
  module Llm
    # An isolated configuration, for one tenant or one request: its own
    # keys, base URLs, default models, transport, egress policy, logging,
    # attachment limits and model registry.
    #
    #   tenant = Cosmos::Llm.context(name: 'acme') do |c|
    #     c.openai.api_key = acme.openai_key
    #     c.egress_policy = Cosmos::Llm::Egress::Policy.allowlist.allow_base_url('https://api.openai.com/v1')
    #   end
    #   tenant.chat(provider: :openai, model: 'gpt-4o').ask('Hi')
    #
    # {Cosmos::Llm.context} copies the default configuration
    # (+Cosmos::Llm.configuration+) as it is then; changing either one
    # afterwards does not change the other.
    #
    # **Which context a request uses.** A {Client}, and the {Chat} on it,
    # keeps the context it was built in ({Client#context}): one built with
    # {#client} or {#chat}, else the current context when it was built.
    # The current context ({Cosmos::Llm.current_context}) is the one whose
    # {#use} block is running, else the default.
    #
    # While a client sends a request, and while a chat runs a verb (its
    # tools included), its context is current, so code that reads the
    # configuration on the way (error redaction, the logger, attachment
    # conversion) and code that builds clients of its own (a subagent, a
    # fallback model) gets the same tenant.
    #
    # **Threads and fibers.** The current context is held in fiber storage
    # (+Fiber[]+), which a thread or fiber started inside {#use} inherits.
    # {ToolPool} also hands it to its worker threads explicitly. A thread
    # started elsewhere, and one already running, is not touched: it keeps
    # its own.
    #
    # The {Cosmos::Llm.default_context} reads +Cosmos::Llm.configuration+
    # as it stands, so it follows +Cosmos::Llm.configure+.
    class ConfigContext
      # Fiber-storage key holding the current context.
      KEY = :cosmos_llm_config_context

      # @return [String, nil] a label for logs and +inspect+
      attr_reader :name

      # @param configuration [Configuration, nil] nil is the default
      #   context, which reads +Cosmos::Llm.configuration+ live
      # @param name [String, Symbol, nil]
      def initialize(configuration = nil, name: nil)
        unless configuration.nil? || configuration.is_a?(Configuration)
          raise ArgumentError, "not a Cosmos::Llm::Configuration: #{configuration.inspect}"
        end

        @configuration = configuration
        @name = name&.to_s
      end

      class << self
        # @return [ConfigContext, nil] the context of the running {#use}
        #   block, nil outside every one
        def active = Fiber[KEY]

        # Runs the block with +context+ as the current one; nil makes the
        # default current.
        #
        # @param context [ConfigContext, nil]
        # @return [Object] the block's value
        def carrying(context)
          previous = Fiber[KEY]
          return yield if previous.equal?(context)

          Fiber[KEY] = context
          begin
            yield
          ensure
            Fiber[KEY] = previous
          end
        end

        # The context +object+ (a {Client}, a {Chat}, a provider) was built
        # in, or the current one when it does not say.
        #
        # @param object [Object]
        # @return [ConfigContext]
        def of(object)
          ctx = object.respond_to?(:context) ? object.context : nil
          ctx.is_a?(ConfigContext) ? ctx : Cosmos::Llm.current_context
        end
      end

      # @return [Configuration]
      def configuration = @configuration || Cosmos::Llm.configuration
      alias config configuration

      # @return [Boolean] whether this is the default context
      def default? = @configuration.nil?

      # A new context copied from this one, changed by +overrides+ (see
      # {Configuration#update}) and then the block.
      #
      # @param name [String, nil] defaults to this context's
      # @param overrides [Hash] +default_provider:+, +transport:+,
      #   +openai: { api_key: ... }+, ...
      # @yield [Configuration] the copy, to change
      # @return [ConfigContext]
      # @raise [ConfigurationError] for an unknown setting, provider or option
      def context(name: self.name, **overrides)
        copy = configuration.dup
        copy.update(overrides) unless overrides.empty?
        yield copy if block_given?
        ConfigContext.new(copy, name: name)
      end

      # Runs the block with this context current, on this fiber and on the
      # threads and fibers it starts.
      #
      # @return [Object] the block's value
      def use(&) = ConfigContext.carrying(default? ? nil : self, &)

      # @return [Boolean] whether this context is the current one
      def current? = Cosmos::Llm.current_context.equal?(self) || (default? && ConfigContext.active.nil?)

      # A {Client} in this context.
      #
      # @param provider [Symbol, String, nil] defaults to the configured
      #   +default_provider+
      # @param options [Hash] as for {Client#initialize}
      # @return [Client]
      def client(provider = nil, options = {}, **more)
        Client.new(provider || configuration.default_provider, options.merge(more).merge(context: self))
      end
      alias new client

      # A {Chat}, or, given messages, one chat completion (see
      # {Cosmos::Llm.chat}).
      #
      # @param messages [Array<Hash>, nil]
      # @param provider [Symbol, String, nil] defaults to +default_provider+
      # @param model [String, nil] defaults to the provider section's +model+
      # @param options [Hash]
      # @return [Chat, Object]
      def chat(messages = nil, provider: nil, model: nil, **options)
        provider ||= configuration.default_provider
        return Chat.new(provider: provider, model: model, **options, context: self) if messages.nil?
        raise ArgumentError, 'messages are required' if messages.empty?

        request_keys = %i[temperature max_tokens top_p frequency_penalty presence_penalty]
        request_params = options.slice(*request_keys)
        client = client(provider, options.except(*request_keys).merge(model: model))
        model_required!(client)
        client.chat(messages: messages, **request_params)
      end

      # One completion, returning its text.
      #
      # @param text [String]
      # @param provider [Symbol, String, nil] defaults to +default_provider+
      # @param model [String, nil] defaults to the provider section's +model+
      # @return [String]
      def complete(text, provider: nil, model: nil, **options)
        raise ArgumentError, 'text is required' if text.nil? || text.to_s.strip.empty?

        client = client(provider, options.merge(model: model))
        model_required!(client)
        client.complete(text)
      end

      # Embeds text (see {Client#embedding}).
      #
      # @param input [String, Array<String>]
      # @param provider [Symbol, String, nil] defaults to +default_provider+
      # @param model [String, nil] defaults to the provider section's
      #   +embedding_model+
      # @return [Embedding]
      def embed(input, provider: nil, model: nil, dimensions: nil, **options)
        client = client(provider, options)
        model ||= client.default_embedding_model
        raise ArgumentError, 'model is required' if model.nil? || model.to_s.strip.empty?

        client.embedding(input, model: model, dimensions: dimensions)
      end

      # @param provider [Symbol, String, nil] defaults to +default_provider+
      # @return [Array<String>] the provider's model ids
      def models(provider = nil, **options) = client(provider, options).models

      # @return [ModelRegistry] see {Configuration#model_registry}
      def model_registry = configuration.model_registry

      # @param id [String]
      # @param provider [Symbol, String, nil]
      # @return [ModelInfo, nil]
      def model_info(id, provider: nil) = model_registry.find(id, provider: provider)

      # @return [String] with secrets masked
      def inspect
        label = default? ? 'default' : (name || format('0x%x', object_id))
        "#<#{self.class.name} #{label} #{configuration.inspect}>"
      end
      alias to_s inspect

      private

      def model_required!(client)
        raise ArgumentError, 'model is required' if client.model.nil? || client.model.to_s.strip.empty?
      end
    end

    class << self
      # A new isolated context, copied from the default configuration
      # (+Cosmos::Llm.configuration+) and changed by +overrides+ and the
      # block. See {ConfigContext}.
      #
      # @param name [String, nil] a label
      # @param overrides [Hash] see {Configuration#update}
      # @yield [Configuration] the copy, to change
      # @return [ConfigContext]
      # @raise [ConfigurationError] for an unknown setting, provider or option
      # @example
      #   ctx = Cosmos::Llm.context(openai: { api_key: tenant.key }, redact_error_messages: true)
      #   ctx.client(:openai, model: 'gpt-4o').complete('Hi')
      def context(name: nil, **overrides, &) = default_context.context(name: name, **overrides, &)

      # @return [ConfigContext] the context that reads +Cosmos::Llm.configuration+
      def default_context = @default_context ||= ConfigContext.new

      # @return [ConfigContext] the one whose {ConfigContext#use} block is
      #   running on this fiber, else {.default_context}
      def current_context = ConfigContext.active || default_context

      # @return [Configuration] {.current_context}'s configuration
      def current_configuration = current_context.configuration
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
