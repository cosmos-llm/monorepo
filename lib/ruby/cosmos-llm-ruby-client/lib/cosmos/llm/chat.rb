# frozen_string_literal: true

require 'forwardable'
require 'json'
require 'cosmos/llm/chat_state'
require 'cosmos/llm/chat_settings_dsl'
require 'cosmos/llm/history'
require 'cosmos/llm/chat_pricing'
require 'cosmos/llm/chat_instructions'
require 'cosmos/llm/chat_inherited_usage'
require 'cosmos/llm/chat_input'
require 'cosmos/llm/chat_loop'
require 'cosmos/llm/chat_tool_options'
require 'cosmos/llm/chat_context_budget'
require 'cosmos/llm/chat_request'
require 'cosmos/llm/chat_fallbacks'
require 'cosmos/llm/chat_cancel'
require 'cosmos/llm/chat_timeline'
require 'cosmos/llm/tool_halt'
require 'cosmos/llm/tool_schema'
require 'cosmos/llm/instrumentation'

module Cosmos
  module Llm
    # A conversation: the history, sticky settings and the model it talks
    # to, behind one object.
    #
    # Everything that defines the conversation is a {ChatState} ({#state},
    # {#to_h}, {.from_h}). What is not data stays on the chat object: the
    # {Client} (keys, egress policy, transport settings), tool handlers and
    # the {#before_request} hook.
    #
    # Settings set with +with_*+ ({ChatSettingsDsl}) stick for the life of
    # the chat, unlike the one-shot setters on {Client}. {#with_model}
    # switches model, or provider, in the middle of a conversation; the
    # content-block replay rules (thinking goes back only to the model that
    # wrote it) keep the history valid.
    #
    # Tools given as objects that respond to +call+ (a +Tool::Definition+)
    # are run by {#ask} and {#complete}: each requested call is answered and
    # the model asked again, up to +max_steps+ requests. The loop is also
    # there as separate verbs ({ChatLoop}): {#generate}, {#run_tools},
    # {#step}, and a tool can end the turn by returning a {ToolHalt}. A tool given as a
    # bare schema hash is only offered, and a reply that calls it is returned
    # for the caller to answer with {#add_tool_result}. A tool that also
    # responds to +call_outcome+ answers with its own content blocks (images,
    # documents) and error flag. A call can wait for an approval, an answer
    # or a task ({ChatInput}); the waiting state is part of the transcript.
    # {#with_fallbacks} names models to try when a request fails at the
    # model or its provider ({ChatFallbacks}). {#cancel} stops a running
    # verb from another thread and leaves a valid history ({ChatCancel}).
    #
    # Mirrors the Rust +Thread+ (+cosmos-llm-tool/src/thread.rs+): an owned
    # history, running usage, {#truncate_to} for "edit and resend", and
    # {History.validate!}.
    #
    # @example
    #   chat = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6')
    #                     .with_instructions('You are terse.')
    #   reply = chat.ask('2+2?') { |chunk| print chunk.text } # => Message
    #   chat.with_model('gpt-4o', provider: :openai).ask('and 3+3?')
    #   chat.usage # => Usage, summed
    class Chat
      extend Forwardable
      include ChatSettingsDsl
      include ChatPricing
      include ChatInheritedUsage
      include ChatInput
      include ChatLoop
      include ChatToolOptions
      include ChatContextBudget
      include ChatRequest
      include ChatFallbacks
      include ChatCancel
      include ChatInstructions
      include ChatTimeline

      # Requests one {#complete} may make before it stops running tools.
      DEFAULT_MAX_STEPS = 10

      # @return [Client] the client requests go through
      attr_reader :client

      # @return [ChatState] the conversation as data
      attr_reader :state

      # @return [Integer] request cap for one {#complete}
      attr_accessor :max_steps

      # @param client [Client, nil] used as given; when nil, one is built
      #   from +provider+ (or the state's) and +client_options+
      # @param provider [Symbol, String, nil]
      # @param model [String, nil] defaults to the state's, then the client's
      # @param state [ChatState, nil] a conversation to continue
      # @param client_options [Hash] passed to {Client.new} (+api_key:+,
      #   +egress_policy:+, +timeout:+, +context:+, ...), and +max_steps:+
      def initialize(client: nil, provider: nil, model: nil, state: nil, **client_options)
        @max_steps = client_options.delete(:max_steps) || DEFAULT_MAX_STEPS
        @client = client || Client.new(provider || state&.provider, client_options)
        @state = initial_state(state || ChatState.new(provider: provider), model)
        @handlers = {}
        @before_request = nil
        @tool_concurrency = @tool_workers = @tool_rounds = @around_tool_call = nil
        @extra_instructions = {}
        @cancel_lock = Mutex.new
        @toolsets = {}
        @toolset_handlers = nil
      end

      # Restores a chat saved with {#to_h}.
      #
      # @param hash [Hash]
      # @param options [Hash] as for {#initialize}; the client is configured
      #   here, never from the saved hash
      # @return [Chat]
      def self.from_h(hash, **options)
        new(state: ChatState.from_h(hash), **options)
      end

      # @see History.validate!
      def self.validate_history(messages) = History.validate!(messages)

      # @return [Hash] {ChatState#to_h}
      def to_h = @state.to_h

      # @return [String] {#to_h} as JSON
      def to_json(*args) = to_h.to_json(*args)

      # @!method messages
      #   @return [Array<Message>] the history, oldest first
      # @!method model
      #   @return [String, nil]
      # @!method provider
      #   @return [Symbol, nil] the provider slug
      # @!method id
      #   @return [String] the chat's id
      # @!method usage
      #   @return [Usage] tokens spent across every request of this chat
      # @!method tools
      #   @return [Array<Hash>] the {ToolSchema} hashes offered to the model
      # @!method settings
      #   @return [ChatSettings]
      def_delegators :@state, :messages, :model, :provider, :id, :usage, :tools, :settings

      # The {ConfigContext} the chat's requests are made in: its client's.
      # While a verb runs ({#ask}, {#complete}, {#step}, ...), tools
      # included, it is the current context, so a subagent or any client a
      # tool builds is made in it too.
      #
      # @return [ConfigContext]
      def context = ConfigContext.of(@client)

      # Moves the chat to another context: its client is built again there
      # ({Client#with_context}), and fallback clients are made afresh.
      #
      # @param context [ConfigContext]
      # @return [self]
      def with_context(context)
        raise ArgumentError, "#{@client.class} cannot change context" unless @client.respond_to?(:with_context)

        @client.with_context(context)
        @fallback_clients = {} if @fallback_clients
        self
      end

      # Switches model, and provider when given. A new provider gets a new
      # {Client} from {Client#clone_with}, which keeps the egress policy and
      # transport settings.
      #
      # @param model [String]
      # @param provider [Symbol, String, nil]
      # @param client_options [Hash] options for the new provider's client
      #   (+api_key:+, ...); only used when the provider changes
      # @return [self]
      def with_model(model, provider: nil, **client_options)
        if provider && provider.to_s != self.provider.to_s
          @client = @client.clone_with(**client_options, provider: provider, model: model)
          @state = @state.with(provider: @client.provider_slug)
        end
        @state = @state.with(model: model)
        self
      end

      # Sets a hook that sees every request body after the protocol has
      # rendered it, just before it is sent. The block changes the hash in
      # place; its return value is ignored. The egress policy is checked
      # again against the changed body.
      #
      # @yield [Hash] the request body
      # @return [self]
      # @example
      #   chat.before_request { |body| body['metadata'] = { 'trace' => trace_id } }
      def before_request(&block)
        @before_request = block && ->(body) { block.call(body).then { body } }
        self
      end

      # Appends a message to the history.
      #
      # @param message [Message, Hash]
      # @return [self]
      def add_message(message)
        @state = @state.with(messages: [*messages, Message.coerce(message)])
        self
      end

      # Answers a tool call the chat did not run itself.
      #
      # @param tool_use_id [String] the id of the {Block::ToolUse}
      # @param content [String, Array<Block>]
      # @param is_error [Boolean]
      # @return [self]
      def add_tool_result(tool_use_id, content, is_error: false)
        add_message(Message.tool_result(tool_use_id, content, is_error: is_error))
      end

      # Drops the user message at +index+ and everything after it, returning
      # that message so it can be edited and sent again. {#usage} keeps what
      # was spent.
      #
      # @param index [Integer]
      # @return [Message]
      # @raise [HistoryError] when +index+ is not a plain user message
      def truncate_to(index)
        msg = index >= 0 ? messages[index] : nil
        unless msg && msg.role == :user && !msg.tool_result?
          raise HistoryError.new(:not_user_message, "message #{index} is not a user message", index: index)
        end

        @state = @state.with(messages: messages.take(index))
        msg
      end

      # Keeps the first +size+ messages and drops the rest, wherever the cut
      # falls (Rust's +history.truncate+), so a failed attempt can be undone
      # before it is run again. {#usage} keeps what was spent.
      #
      # @param size [Integer]
      # @return [Array<Message>] the messages dropped
      # @raise [HistoryError] when the cut would leave a tool call without
      #   its result
      def rewind_to(size)
        kept = messages.take([size, 0].max).tap { |k| History.validate!(k) }
        messages.drop(kept.size).tap { @state = @state.with(messages: kept) }
      end

      # The request this chat would send next, as a {CompletionRequest}:
      # instructions first, then the history, the settings and the tools
      # (lowered for the current provider's protocol). The tool choice
      # ({ChatSettings#tool_choice_for}) goes only with tools, unless it
      # forces a call, which raises. With a context budget
      # ({ChatContextBudget#with_context_budget}) the history is the fitted
      # one; {#messages} stays whole.
      #
      # @return [CompletionRequest]
      # @raise [InvalidToolChoiceError] for a choice the tools cannot satisfy
      def completion_request = build_request(model, @client, settings).first

      private

      # The state with the client's provider, and a model: the one given,
      # else the state's, else the client's.
      def initial_state(state, model)
        state.with(provider: @client.provider_slug || state.provider, model: model || state.model || @client.model)
      end

      # Runs the block with {#context} current.
      def in_context(&) = context.use(&)

      # Sends one request, through the fallbacks when there are any.
      def request(&)
        @fallbacks ? request_with_fallbacks(&) : request_on(primary_route, settings, &)
      end

      # Sends one request to +route+ ({ChatFallbacks::Route}) with
      # +chat_settings+, and records the reply and its usage.
      #
      # The run's {CancelToken} is checked before, at each stream chunk and
      # once the reply is in: a reply that arrives after a cancel is not
      # kept (its usage is), and a cancelled stream leaves the text the
      # caller saw ({ChatCancel}).
      def request_on(route, chat_settings, &block)
        CancelToken.check!
        seen = block && StreamAccumulator.new
        reply = timeline_request(guarded_stream(block, seen)) { |stream| send_request(route, chat_settings, &stream) }
        spend(reply.meta[:usage])
        CancelToken.check!
        @state = @state.with(messages: [*messages, reply])
        reply
      rescue CancelledError
        keep_partial(seen, route, spent: !reply.nil?)
        raise
      end

      def send_request(route, chat_settings, &)
        request, fit = build_request(route.model, route.client, chat_settings)
        report_fit(fit)
        route.client.reply(request.to_params.merge(chat_settings.reply_options), before_send: @before_request, &)
      end

      def spend(spent)
        @state = @state.with(usage: usage + spent) if spent
      end

      def protocol_class(client = @client)
        klass = client.provider&.class
        klass.respond_to?(:protocol_class) ? klass.protocol_class : nil
      end
    end

    # How a {Chat} runs one tool call.
    #
    # @api private
    module ToolRun
      # Runs +call+. A handler with +call_outcome+ (a +Tool::Definition+)
      # gives its own content blocks and error flag; any other gets its value
      # as text, and an exception it raises as an error. A {ToolTask} the
      # tool returns, or the questions it asked ({InputRequiredError}), pause
      # the call.
      #
      # @param handler [#call]
      # @param call [Block::ToolUse]
      # @return [Array] +[:result, content, failure]+ (failure: +nil+ on
      #   success, the exception raised, or +:tool_error+ when the outcome
      #   says it failed), +[:halt, content, failure]+ when the tool
      #   returned a {ToolHalt}, +[:task, ToolTask]+ or
      #   +[:input, Array<HumanInputRequest>]+
      # @raise [CancelledError] when the tool stopped for a cancel
      def self.call(handler, call)
        input = call.input || {}
        settle(handler.respond_to?(:call_outcome) ? handler.call_outcome(input, call) : handler.call(input))
      rescue InputRequiredError => e
        [:input, e.requests]
      rescue CancelledError
        raise
      rescue StandardError => e
        [:result, "#{e.class}: #{e.message}", e]
      end

      # Carries on a call paused on +task+ through the handler's
      # +resume_outcome(task, input, call)+.
      #
      # @param handler [Object]
      # @param task [ToolTask]
      # @param call [Block::ToolUse]
      # @return [Array] as for {.call}
      def self.resume(handler, task, call)
        unless handler.respond_to?(:resume_outcome)
          return [:result, "#{call.name} returned a task but cannot resume it", :tool_error]
        end

        settle(handler.resume_outcome(task, call.input || {}, call))
      rescue InputRequiredError => e
        [:input, e.requests]
      rescue CancelledError
        raise
      rescue StandardError => e
        [:result, "#{e.class}: #{e.message}", e]
      end

      # @api private
      def self.settle(value)
        return [:task, value] if value.is_a?(ToolTask)
        return [:halt, *settle(value.content).drop(1)] if value.is_a?(ToolHalt)
        if value.respond_to?(:content) && value.respond_to?(:is_error)
          return [:result, value.content, value.is_error ? :tool_error : nil]
        end

        [:result, value.is_a?(String) ? value : JSON.generate(value), nil]
      end
    end
  end
end
