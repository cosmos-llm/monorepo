# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/chat_completions'
require 'cosmos/llm/providers/openrouter_routing'

module Cosmos
  module Llm
    module Providers
      # OpenRouter, which speaks OpenAI chat completions.
      #
      # On top of {Protocols::ChatCompletions} it adds a provider-routing
      # preference ({Routing}), applied to every request as a request
      # decorator, and +report_route:+, which asks OpenRouter which upstream
      # served each request ({OpenRouterResponse#served_by}).
      class OpenRouter < Cosmos::Llm::Provider
        BASE_URL = 'https://openrouter.ai/api/v1'

        # A chat-completions response that also reads OpenRouter's routing
        # metadata.
        class OpenRouterResponse < Protocols::ChatCompletions::Response
          # The upstream provider that actually served this request.
          #
          # Populated only when the provider was built with
          # `report_route: true`, and absent on a cache hit even then, so nil
          # means "not stated" rather than "not routed".
          #
          # This is what makes a routing preference verifiable: without it, an
          # `order` that silently fell through to a fallback looks exactly like
          # one that was honoured.
          #
          # @return [String, nil] e.g. "Anthropic"
          def served_by
            selected_endpoint&.dig('provider')
          end

          # The model the serving provider ran, which differs from the requested
          # one when a `models` fallback was used.
          #
          # @return [String, nil]
          def served_model
            selected_endpoint&.dig('model')
          end

          # How many providers were tried before one succeeded.
          #
          # Greater than one means the preferred provider failed and routing
          # moved on -- the signal that a preference was not honoured.
          #
          # @return [Integer, nil]
          def routing_attempts
            routing_metadata&.dig('attempt')
          end

          # The raw `openrouter_metadata` block, when present.
          #
          # The shape is explicitly additive, so read it defensively rather than
          # assuming any particular key survives.
          #
          # @return [Hash, nil]
          def routing_metadata
            meta = @raw_response['openrouter_metadata']
            meta.is_a?(Hash) ? meta : nil
          end

          private

          # Prefers the endpoint marked selected, falling back to the last
          # recorded attempt: a partial metadata block can carry one without the
          # other.
          def selected_endpoint
            meta = routing_metadata
            return nil unless meta

            available = meta.dig('endpoints', 'available')
            if available.is_a?(Array)
              selected = available.find { |e| e.is_a?(Hash) && e['selected'] }
              return selected if selected
            end

            attempts = meta['attempts']
            attempts.is_a?(Array) ? attempts.last : nil
          end
        end

        api_key_env 'OPENROUTER_API_KEY'
        protocol :chat_completions, Protocols::ChatCompletions, response_class: OpenRouterResponse,
                                                                reasoning: :openrouter
        legacy_constants 'OpenRouter'

        # @param api_key [String, nil] OpenRouter API key
        # @param routing [Routing, Hash, nil] provider-routing preference applied
        #   to every request. A request carrying its own `provider` block
        #   replaces this wholesale rather than merging field by field: merging
        #   would let a client-wide `only` leak into a request that asked to
        #   route purely by price, which is the opposite of what a per-request
        #   preference should mean.
        # @param report_route [Boolean] ask OpenRouter which upstream served each
        #   request. Off by default because it enlarges every response for
        #   callers who never read it. Worth enabling whenever a routing
        #   preference is set: it is the only way to tell an `order` that was
        #   honoured from one that quietly fell through to a fallback.
        # @param base_url [String, nil] defaults to {BASE_URL}
        def initialize(api_key: nil, routing: nil, report_route: false, base_url: nil)
          super(api_key: api_key, base_url: base_url)
          @routing = normalize_routing(routing)
          @report_route = report_route
        end

        # @return [Routing, nil] the routing preference applied to every request
        attr_reader :routing

        # @return [Boolean] whether responses carry the serving provider
        attr_reader :report_route

        private

        def headers(operation)
          out = super
          out['X-OpenRouter-Metadata'] = 'enabled' if @report_route && %i[chat stream].include?(operation)
          out
        end

        # Applies the client-wide routing default, leaving a per-request
        # `provider` block untouched where the caller set one.
        def prepare_request(request)
          return request if @routing.nil? || @routing.empty?
          return request if request.extra.key?('provider')

          request.with(extra: request.extra.merge('provider' => @routing.to_h))
        end

        # Asks for the charged cost in +usage+ (+usage: { include: true }+),
        # as the Rust client does, unless the caller set +usage+ itself.
        # Requesting it costs nothing; without it {Usage#cost} is nil.
        def finalize_body(operation, body, _request)
          return body unless %i[chat stream].include?(operation)
          return body if body.key?('usage') || body.key?(:usage)

          body.merge('usage' => { 'include' => true })
        end

        # Coerces a Routing, a Hash, or nil into a Routing (or nil).
        def normalize_routing(routing)
          case routing
          when nil then nil
          when Routing then routing
          when Hash then Routing.from_h(routing)
          else
            raise ArgumentError,
                  "routing must be a #{Routing} or a Hash, got #{routing.class}."
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
