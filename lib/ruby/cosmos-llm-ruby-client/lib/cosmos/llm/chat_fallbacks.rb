# frozen_string_literal: true

require 'cosmos/llm/errors'
require 'cosmos/llm/failure'
require 'cosmos/llm/model_health'
require 'cosmos/llm/transport'
require 'cosmos/llm/instrumentation'
require 'cosmos/llm/chat_fallbacks/router'

module Cosmos
  module Llm
    # A model a {Chat} may fall back to: a model id, and the provider
    # serving it (nil: the chat's own provider).
    #
    # @example
    #   Cosmos::Llm::FallbackTarget.coerce('gpt-4o-mini')
    #   Cosmos::Llm::FallbackTarget.coerce(model: 'claude-haiku-4-5', provider: :anthropic)
    FallbackTarget = Data.define(:model, :provider) do
      def initialize(model:, provider: nil)
        raise ArgumentError, 'a fallback needs a model' if model.nil? || model.to_s.empty?

        super(model: model.to_s, provider: provider&.to_sym)
      end

      # @param value [FallbackTarget, String, Symbol, Hash]
      # @return [FallbackTarget]
      def self.coerce(value)
        case value
        when FallbackTarget then value
        when String, Symbol then new(model: value)
        when Hash then from_h(value)
        else raise ArgumentError, "cannot fall back to #{value.inspect}; give a model id or { model:, provider: }"
        end
      end

      # @param hash [Hash] string or symbol keys
      # @return [FallbackTarget]
      def self.from_h(hash)
        h = hash.to_h.transform_keys(&:to_sym)
        new(model: h[:model], provider: h[:provider])
      end

      # @return [Hash] string keys; no provider when unset
      def to_h = { 'model' => model, 'provider' => provider&.to_s }.compact
    end

    # Fallback models for a {Chat}, coordinated with the transport's
    # retries.
    #
    # {#with_fallbacks} names the models to try, in order, when a request
    # fails with an error that implicates the model or its provider. The
    # fallback request is the same request: the history, the instructions,
    # the tools (lowered for the fallback's protocol) and the settings. The
    # one difference is thinking: signed thinking replays only to the model
    # that wrote it, so the protocol strips it for another model, and a
    # thinking setting is fitted to the fallback model's registry entry as
    # for any model switch.
    #
    # **Retries are not multiplied.** While another model is left to try,
    # the transport does not retry a timeout or a failed connection on the
    # same model, nor wait longer than {Transport::FALLBACK_WAIT_MS} for a
    # rate limit or overload ({Transport.with_fallback_ready}): the
    # fallback takes the request at once. Short waits are still retried in
    # place, since they cost less than a model switch. The last model is
    # retried as configured.
    #
    # **Only failures of the model or provider fall back** ({DEFAULT_ON},
    # the Rust +implicates_model+ list). An invalid request, an overlong
    # context, a content filter, a configuration error, an authentication
    # or quota error, and a cancellation fail the same way on the next model
    # (or are the caller's), so they are raised. Nor does a request fall
    # back once stream chunks have reached the caller's block, since the
    # caller has seen part of an answer already.
    #
    # A fallback that answered takes the rest of that {ChatLoop#complete}
    # (its tool rounds too); the next one starts on the chat's own model
    # again. The chat's {Chat#model} does not change; each reply's
    # +meta[:model]+ names the model that wrote it, and a fallback's reply
    # has +meta[:fallback_for]+, the chat's own model.
    #
    # Each fallback, and each retry without a dropped parameter, sends a
    # +fallback+ event ({Instrumentation::FallbackEvent}) and calls the
    # {#before_fallback} hook.
    #
    # @example
    #   chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o')
    #                     .with_fallbacks('gpt-4o-mini', { model: 'claude-haiku-4-5', provider: :anthropic })
    #   chat.ask('Summarize the incident')
    module ChatFallbacks
      # The failure categories that fall back by default: the ones that
      # implicate the model or its provider ({ModelHealth::IMPLICATING}).
      DEFAULT_ON = ModelHealth::IMPLICATING

      # How long a failure marks a model degraded in the +health:+ registry,
      # by default: 5 minutes, in seconds.
      DEFAULT_HEALTH_TTL = 300

      # Sets the models to fall back to, in order.
      #
      # @param models [Array<String, Hash, FallbackTarget>] a model id (on
      #   the chat's provider) or +{ model:, provider: }+; none removes the
      #   fallbacks. A Hash's other keys (+api_key:+, +base_url:+, ...) are
      #   options for the client of a fallback on another provider, which
      #   is otherwise configured from {Cosmos::Llm.configuration}; they are
      #   kept on the chat object, not in its state
      # @param on [Array<Symbol, Class>] failure categories
      #   ({Failure::CATEGORIES}) and error classes that fall back;
      #   {DEFAULT_ON} by default. A cancellation never does.
      # @param drop_unsupported [Boolean] when a model rejects a parameter
      #   ({UnsupportedParameterError}, or a provider 400 naming the
      #   parameter), send the same request to the same model once more
      #   without it: the temperature, +top_p+, the output cap, the stop
      #   sequences, the tool choice, thinking, or a key of the chat's
      #   provider params. Each is dropped at most once per model; the next
      #   model starts from the settings as written, and the chat keeps its
      #   settings. Works with no fallback models too.
      # @param health [ModelHealth, nil] skip models it marks degraded (all
      #   are tried when every one is), and mark a model that fails with a
      #   category that implicates it
      # @param health_ttl [Numeric] seconds a failure's mark lasts
      # @return [self]
      def with_fallbacks(*models, on: DEFAULT_ON, drop_unsupported: false, health: nil,
                         health_ttl: DEFAULT_HEALTH_TTL)
        @fallback_clients = {}
        @fallbacks = FallbackPolicy.build(models.flatten.compact, on: on, drop_unsupported: drop_unsupported,
                                                                  health: health, health_ttl: health_ttl)
        self
      end

      # @return [Array<FallbackTarget>] the fallback models, in order
      def fallbacks = @fallbacks&.targets || []

      # Sets a hook called before each fallback, and before each retry
      # without a dropped parameter, with the {Instrumentation::FallbackEvent}.
      #
      # @yield [Instrumentation::FallbackEvent]
      # @return [self]
      def before_fallback(&block)
        @before_fallback = block
        self
      end

      private

      # Runs one {ChatLoop#complete}: a fallback that answers a request
      # answers the rest of it.
      def fallback_run
        outer = @fallback_scope
        @fallback_scope = {}
        yield
      ensure
        @fallback_scope = outer
      end

      def primary_route = FallbackRouter::Route.new(@client, provider, model, {})

      # One request, moving through the fallback models as the policy says.
      def request_with_fallbacks(&)
        routes = fallback_routes
        stand_in = @fallback_scope&.[](:stand_in)
        start = (stand_in && routes.index { |r| r.key == stand_in }) || 0
        router = FallbackRouter.new(@fallbacks, routes, start, settings) { |route| client_for(route) }
        loop do
          reply = attempt_route(router, &)
          return stood_in(router.route, reply) if reply
        end
      end

      # One attempt on the router's current route: the reply, or nil after
      # a failure the router moved past. A failure it cannot move past, or
      # one after stream chunks reached the caller, is raised.
      def attempt_route(router, &block)
        streamed = false
        tracked = block && proc { |chunk| (streamed = true) && block.call(chunk) }
        router.ready { request_on(router.route, router.settings, &tracked) }
      rescue CancelledError
        raise
      rescue StandardError => e
        raise if streamed

        announce_fallback(router.advance(e) || raise)
        nil
      end

      # The chat's model and the fallbacks, as routes; degraded ones left
      # out unless all are. Clients for other providers are built when
      # reached.
      def fallback_routes
        health = @fallbacks.health
        routes = [primary_route, *target_routes].uniq(&:key)
        healthy = health ? routes.reject { |r| health.degraded?(r.model) } : routes
        healthy.empty? ? routes : healthy
      end

      def target_routes
        @fallbacks.targets.zip(@fallbacks.client_options).map do |target, options|
          FallbackRouter::Route.new(nil, target.provider || provider, target.model, options)
        end
      end

      def client_for(route)
        return @client if route.provider.to_s == provider.to_s

        key = [route.provider.to_s, route.options]
        @fallback_clients[key] ||= @client.clone_with(**route.options, provider: route.provider, model: route.model)
      end

      # A fallback's reply records whom it stood in for, and takes the rest
      # of the run.
      def stood_in(route, reply)
        return reply if route.key == primary_route.key

        @fallback_scope[:stand_in] = route.key if @fallback_scope
        marked = reply.with(meta: reply.meta.merge(fallback_for: model))
        @state = @state.with(messages: [*messages[0...-1], marked])
        marked
      end

      def announce_fallback(move)
        event = move.to_event
        Instrumentation.emit('fallback') { event }
        @before_fallback&.call(event)
      end
    end
  end
end
