# frozen_string_literal: true

require 'cosmos/llm/errors'
require 'cosmos/llm/failure'
require 'cosmos/llm/model_health'
require 'cosmos/llm/transport'
require 'cosmos/llm/instrumentation'

module Cosmos
  module Llm
    # What {ChatFallbacks#with_fallbacks} set: the targets, the categories
    # and classes that fall back, whether to drop rejected parameters, the
    # health registry, and the client options of each target.
    #
    # @api private
    FallbackPolicy = Struct.new(:targets, :on, :drop_unsupported, :health, :health_ttl, :client_options) do
      # @param models [Array<String, Hash, FallbackTarget>]
      # @return [FallbackPolicy, nil] nil when there is nothing to do
      def self.build(models, on:, drop_unsupported:, health:, health_ttl:)
        return nil if models.empty? && !drop_unsupported && health.nil?

        new(models.map { |m| target_of(m) }.freeze, triggers(on), drop_unsupported, health, health_ttl,
            models.map { |m| options_of(m) }.freeze)
      end

      # @api private
      def self.triggers(on) = Array(on).map { |item| item.is_a?(Module) ? item : Failure.category(item) }.freeze

      # @api private
      def self.target_of(model) = FallbackTarget.coerce(model.is_a?(Hash) ? model.slice(:model, :provider) : model)

      # @api private
      def self.options_of(model) = model.is_a?(Hash) ? model.except(:model, :provider) : {}

      # @param error [Exception]
      # @return [Boolean] whether +error+ moves on to the next model; a
      #   cancellation never does
      def falls_back?(error)
        return false if error.is_a?(CancelledError)

        category = Failure.classify_error(error).category
        return false if category == :cancelled

        on.any? { |item| item.is_a?(Module) ? error.is_a?(item) : item == category }
      end

      # @return [Array<Symbol>] the categories the transport hands to a
      #   fallback ({Transport.with_fallback_ready})
      def categories
        on.filter_map do |item|
          next item unless item.is_a?(Module)

          Failure.error_category(item.allocate) if item.is_a?(Class)
        end.uniq
      end
    end

    # The attempts of one {Chat} request across its fallback routes: which
    # route is current, which settings were dropped on it, and where a
    # failure moves to.
    #
    # @api private
    class FallbackRouter
      # Parameter names a provider may reject, and the {ChatSettings} field
      # that sends each. Anything else is looked up in the chat's +params+.
      DROPPABLE = {
        'temperature' => :temperature, 'top_p' => :top_p, 'max_tokens' => :max_tokens,
        'max_completion_tokens' => :max_tokens, 'max_output_tokens' => :max_tokens, 'stop' => :stop,
        'stop_sequences' => :stop, 'tool_choice' => :tool_choice, 'thinking' => :thinking,
        'reasoning' => :thinking, 'reasoning_effort' => :thinking, 'thinking_config' => :thinking
      }.freeze

      # A model to send to, with the client that reaches it (built when
      # first needed) and the options for building it.
      Route = Struct.new(:client, :provider, :model, :options) do
        # @return [Array(String, String)]
        def key = [provider&.to_s, model.to_s]
      end

      # A move after a failed attempt: to another route, or to the same one
      # without +dropped+.
      Move = Data.define(:from, :to, :error, :attempt, :dropped, :marked) do
        # @return [Instrumentation::FallbackEvent]
        def to_event
          Instrumentation::FallbackEvent.new(
            **ends, attempt: attempt, error: error.class.name, category: Failure.classify_error(error).category,
                    dropped_parameter: dropped&.to_s, health_marked: marked
          )
        end

        private

        def ends
          { from_provider: from.provider&.to_s, from_model: from.model, to_provider: to.provider&.to_s,
            to_model: to.model }
        end
      end

      # @return [Route] the route the next attempt goes to
      attr_reader :route

      # @param policy [FallbackPolicy]
      # @param routes [Array<Route>]
      # @param start [Integer] the first route's index
      # @param settings [ChatSettings] as written
      # @yield [Route] builds the client for a route
      def initialize(policy, routes, start, settings, &client_for)
        @policy = policy
        @routes = routes
        @index = start
        @base = settings
        @client_for = client_for
        @dropped = []
        @attempt = 0
        @route = routes[start]
        @route.client ||= client_for.call(@route)
      end

      # @return [ChatSettings] the settings as written, without the ones
      #   dropped on this route
      def settings
        @dropped.reduce(@base) do |s, drop|
          drop.is_a?(Symbol) ? s.with(drop => nil) : s.with(params: s.params.except(drop.delete_prefix('params.')))
        end
      end

      # Runs the attempt, telling the transport a fallback is ready while
      # another route is left.
      #
      # @return [Object] the block's value
      def ready(&)
        return yield if @index >= @routes.size - 1

        Transport.with_fallback_ready(@policy.categories, &)
      end

      # Moves past +error+: to the same route without the parameter it
      # rejected, or to the next route the policy allows.
      #
      # @param error [StandardError]
      # @return [Move, nil] nil when +error+ is to be raised
      def advance(error)
        @attempt += 1
        drop = droppable(error)
        return drop_move(error, drop) if drop
        return nil unless @policy.falls_back?(error)

        marked = mark_health(error)
        next_index = next_route
        next_index && route_move(error, next_index, marked)
      end

      private

      def drop_move(error, drop)
        @dropped << drop
        Move.new(from: @route, to: @route, error: error, attempt: @attempt, dropped: drop, marked: false)
      end

      def route_move(error, index, marked)
        from = @route
        @index = index
        @route = @routes[index]
        @dropped = []
        Move.new(from: from, to: @route, error: error, attempt: @attempt, dropped: nil, marked: marked)
      end

      # The next route whose client can be built. A fallback on a provider
      # that cannot be configured (no such provider, a missing option) is
      # skipped.
      def next_route
        (@index + 1...@routes.size).find do |i|
          route = @routes[i]
          route.client ||= @client_for.call(route)
        rescue ConfigurationError, NameError
          false
        end
      end

      # The setting to leave out after +error+, or nil.
      def droppable(error)
        return nil unless @policy.drop_unsupported

        name = rejected_parameter(error)
        drop = name && setting_for(name)
        drop unless @dropped.include?(drop)
      end

      def setting_for(name)
        field = DROPPABLE[name]
        return (field unless @base.public_send(field).nil?) if field

        "params.#{name}" if @base.params.key?(name)
      end

      # The parameter +error+ says the model rejected.
      def rejected_parameter(error)
        return error.parameter if error.is_a?(UnsupportedParameterError)
        return nil unless error.is_a?(InvalidRequestError) && error.param
        return nil unless Failure.classify_error(error).category == :invalid_request

        error.param.to_s.split(/[.\[]/).first
      end

      def mark_health(error)
        return false unless @policy.health

        category = Failure.classify_error(error).category
        !@policy.health.mark_failure(@route.model, category, ttl: @policy.health_ttl).nil?
      end
    end
  end
end
