# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'cosmos/llm/message'
require 'cosmos/llm/usage'
require 'cosmos/llm/tool_schema'
require 'cosmos/llm/response_schema'
require 'cosmos/llm/reasoning'
require 'cosmos/llm/cache_policy'
require 'cosmos/llm/tool_choice'
require 'cosmos/llm/context_budget'

module Cosmos
  module Llm
    # The sticky request settings of a {Chat}: applied to every request until
    # changed. Unset fields are nil and are not sent.
    #
    # - +instructions+: the system prompt. It is sent as a leading system
    #   message and is not part of {ChatState#messages}, so it can be swapped
    #   between turns (the Rust thread keeps it on the loop, not the history).
    # - +params+: provider fields sent verbatim (+CompletionRequest#extra+).
    # - +schema+: a {ResponseSchema} the replies must match, sent as
    #   +response_format+. A +response_format+ in +params+ wins over it.
    # - +thinking+: a {Reasoning}, sent as +CompletionRequest#reasoning+.
    #   It is stored as asked (+:default+ stays +:default+) and fitted to
    #   the model at each request, so a model switch re-resolves it.
    # - +split_think_tags+: move +<think>+ spans in replies to thinking
    #   ({ThinkTags}).
    # - +caching+: a {CachePolicy}; each request gets its breakpoints.
    # - +tool_choice+: a {ToolChoice}, or a provider-shaped value sent as
    #   it is. A forced choice holds for the first request of a turn only
    #   ({#tool_choice_for}).
    # - +tool_calls+: the most tool calls one reply may have run (1 also
    #   asks the provider for one call per reply); see
    #   {Chat#with_tool_options}.
    # - +context_budget+: a {ContextBudget} each request's history is
    #   fitted to ({Chat#with_context_budget}); the transcript keeps
    #   every result whole.
    #
    # @example
    #   Cosmos::Llm::ChatSettings.new(temperature: 0.2).to_h # => { 'temperature' => 0.2 }
    ChatSettings = Data.define(:instructions, :temperature, :max_tokens, :top_p, :stop, :tool_choice, :params,
                               :schema, :thinking, :split_think_tags, :caching, :tool_calls, :context_budget) do
      def initialize(instructions: nil, temperature: nil, max_tokens: nil, top_p: nil, stop: nil, # rubocop:disable Metrics/ParameterLists
                     tool_choice: nil, params: {}, schema: nil, thinking: nil, split_think_tags: nil, caching: nil,
                     tool_calls: nil, context_budget: nil)
        super(instructions: instructions, temperature: temperature, max_tokens: max_tokens, top_p: top_p,
              stop: stop, tool_choice: ChatSettings.stored_choice(tool_choice),
              params: JSON.parse(JSON.generate(params || {})).freeze,
              schema: schema && (schema.is_a?(ResponseSchema) ? schema : ResponseSchema.from_h(schema)),
              thinking: Reasoning.coerce(thinking), split_think_tags: split_think_tags ? true : nil,
              caching: CachePolicy.coerce(caching), tool_calls: tool_calls&.to_i,
              context_budget: ContextBudget.coerce(context_budget))
      end

      # A {ToolChoice} saved by {#to_h} comes back as one; anything else
      # is kept as it was given.
      #
      # @api private
      def self.stored_choice(value)
        mode = value.is_a?(Hash) && (value['mode'] || value[:mode])
        mode ? ToolChoice.from_h(value) : value
      end

      # The tool choice a request sends: {#tool_choice}, with
      # +parallel: false+ when {#tool_calls} is 1, and relaxed to +:auto+
      # ({ToolChoice#relaxed}) when +after_tools+ (the request answers tool
      # results), so a forced choice cannot keep the model calling tools
      # forever. A provider-shaped value {ToolChoice.recognize} cannot read
      # is sent as it is.
      #
      # @param after_tools [Boolean]
      # @return [ToolChoice, Object, nil]
      def tool_choice_for(after_tools: false)
        choice = ToolChoice.recognize(tool_choice)
        return tool_choice if tool_choice && choice.nil?

        choice = one_call(choice) if tool_calls == 1
        after_tools ? choice&.relaxed : choice
      end

      # +choice+ (or +:auto+) asking for one call per reply, unless it says
      # otherwise.
      #
      # @api private
      def one_call(choice)
        choice ||= ToolChoice.new(mode: :auto)
        choice.parallel.nil? ? choice.with(parallel: false) : choice
      end

      # @param hash [Hash, nil] string or symbol keys
      # @return [ChatSettings]
      def self.from_h(hash)
        hash = (hash || {}).transform_keys(&:to_sym)
        new(**hash.slice(*members))
      end

      # @return [Hash] string keys, unset fields left out
      def to_h
        hash = members.to_h { |m| [m.to_s, public_send(m).then { |v| v.is_a?(Data) ? v.to_h : v }] }
        hash.delete('params') if params.empty?
        JSON.parse(JSON.generate(hash.compact))
      end

      # @param messages [Array<Message>]
      # @return [Array<Message>] +messages+ after the instructions, as a
      #   leading system message, when there are any
      def history_for(messages) = instructions ? [Message.system(instructions), *messages] : messages

      # +request+ with the {CachePolicy}'s breakpoints, when caching is on.
      #
      # @param request [CompletionRequest]
      # @param protocol [Class, nil]
      # @return [CompletionRequest]
      def with_cache(request, protocol) = caching ? caching.apply(request, protocol) : request

      # Options for {Client#reply} that are not request fields.
      #
      # @return [Hash{Symbol => Object}]
      def reply_options = split_think_tags ? { split_think_tags: true } : {}

      # The request fields these settings add, symbol keys.
      #
      # @return [Hash]
      #
      # @param after_tools [Boolean] see {#tool_choice_for}
      def request_fields(after_tools: false)
        { temperature: temperature, max_tokens: max_tokens, top_p: top_p, stop: stop,
          tool_choice: tool_choice_for(after_tools: after_tools), response_format: schema&.to_response_format,
          thinking: thinking }.compact.merge(params.transform_keys(&:to_sym))
      end
    end

    # Everything a {Chat} is, as plain data: the conversation, its settings,
    # the tools offered (schemas only) and the tokens spent.
    #
    # {#to_h} / {.from_h} are the persistence format (+v+ is the version).
    # A chat restored with {Chat.from_h} sends the same request body as the
    # one it was saved from. Client configuration (API keys, the egress
    # policy, transport settings) is deliberately not part of it: a stored
    # transcript must not be able to widen what the client may reach.
    #
    # - +messages+: the history, oldest first, without the instructions.
    # - +tools+: {ToolSchema} hashes.
    # - +usage+: the {Usage} summed over every request, including ones whose
    #   messages were since dropped by {Chat#truncate_to}, and including
    #   +inherited+.
    # - +inherited+: the part of +usage+ that tools spent on the chat's
    #   behalf (subagents), by source ({InheritedUsage}); saved as
    #   +inherited_usage+, only when there is some.
    #
    # @example
    #   state = Cosmos::Llm::ChatState.new(provider: :openai, model: 'gpt-4o')
    #   Cosmos::Llm::ChatState.from_h(state.to_h) == state # => true
    ChatState = Data.define(:id, :provider, :model, :settings, :tools, :messages, :usage, :inherited) do
      def initialize(provider:, id: SecureRandom.uuid, model: nil, settings: ChatSettings.new, # rubocop:disable Metrics/ParameterLists
                     tools: [], messages: [], usage: Usage.new, inherited: {})
        super(id: id.to_s, provider: provider&.to_sym, model: model, settings: settings,
              tools: tools.map { |t| ToolSchema.normalize(t) }.freeze,
              messages: messages.map { |m| Message.coerce(m) }.freeze, usage: Usage.coerce(usage) || Usage.new,
              inherited: (inherited || {}).to_h { |source, u| [source.to_s, Usage.coerce(u)] }.freeze)
      end

      # @param hash [Hash] string or symbol keys
      # @return [ChatState]
      # @raise [ArgumentError] for a newer format version
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        version = hash.fetch('v', ChatState::VERSION)
        raise ArgumentError, "unsupported chat state version #{version}" if version > ChatState::VERSION

        new(id: hash['id'] || SecureRandom.uuid, provider: hash['provider'], model: hash['model'],
            settings: ChatSettings.from_h(hash['settings']), tools: hash['tools'] || [],
            messages: hash['messages'] || [], usage: hash['usage'] || Usage.new,
            inherited: hash['inherited_usage'] || {})
      end

      # @param json [String]
      # @return [ChatState]
      def self.from_json(json) = from_h(JSON.parse(json))

      # @return [Hash] string keys
      def to_h
        hash = { 'v' => ChatState::VERSION, 'id' => id, 'provider' => provider&.to_s, 'model' => model,
                 'settings' => settings.to_h, 'tools' => tools, 'messages' => messages.map(&:to_h),
                 'usage' => usage.to_h }
        hash['inherited_usage'] = inherited.transform_values(&:to_h) unless inherited.empty?
        hash.compact
      end

      # @return [String] {#to_h} as JSON
      def to_json(*args) = to_h.to_json(*args)
    end

    # The current {ChatState} format version.
    ChatState::VERSION = 1
  end
end
