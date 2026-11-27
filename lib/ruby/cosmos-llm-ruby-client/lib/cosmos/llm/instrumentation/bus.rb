# frozen_string_literal: true

module Cosmos
  module Llm
    # Instrumenters: where {Instrumentation.emit} sends events.
    module Instrumentation
      # Suffix of the names sent through +ActiveSupport::Notifications+.
      NAMESPACE = 'cosmos_llm'

      # Whether +pattern+ selects the event named +name+. +nil+ selects
      # everything, a String the one name (with or without the
      # +.cosmos_llm+ suffix), a Regexp any name it matches.
      #
      # @api private
      def self.match?(pattern, name)
        case pattern
        when nil then true
        when Regexp then pattern.match?(name)
        else [name, "#{name}.#{NAMESPACE}"].include?(pattern.to_s)
        end
      end

      # The built-in instrumenter: an in-process publish/subscribe list.
      #
      # Subscribers run synchronously, in the thread that sent the event,
      # in the order they subscribed. One that raises is reported to the
      # logger (or +warn+) and does not stop the others or the request.
      #
      # @example
      #   bus = Cosmos::Llm::Instrumentation::Bus.new
      #   handle = bus.subscribe('usage') { |event| totals << event.payload.usage }
      #   bus.unsubscribe(handle)
      class Bus
        Subscription = Struct.new(:pattern, :block)

        def initialize
          @subscriptions = []
          @mutex = Mutex.new
        end

        # @param pattern [String, Regexp, nil] see {Instrumentation.match?}
        # @yieldparam event [Event]
        # @return [Object] a handle for {#unsubscribe}
        def subscribe(pattern = nil, &block)
          raise ArgumentError, 'subscribe needs a block' unless block

          sub = Subscription.new(pattern, block)
          @mutex.synchronize { @subscriptions = [*@subscriptions, sub].freeze }
          sub
        end

        # @param handle [Object] what {#subscribe} returned
        # @return [void]
        def unsubscribe(handle)
          @mutex.synchronize { @subscriptions = @subscriptions.reject { |s| s.equal?(handle) }.freeze }
        end

        # @param name [String]
        # @return [Boolean] whether any subscriber wants +name+
        def listening?(name)
          @subscriptions.any? { |s| Instrumentation.match?(s.pattern, name) }
        end

        # @param event [Event]
        # @return [void]
        def publish(event)
          @subscriptions.each do |sub|
            next unless Instrumentation.match?(sub.pattern, event.name)

            begin
              sub.block.call(event)
            rescue StandardError => e
              Instrumentation.subscriber_failed(event, e)
            end
          end
        end
      end

      # Sends events through +ActiveSupport::Notifications+ (or anything
      # with its +instrument+ / +subscribe+ / +unsubscribe+ methods) as
      # +"<name>.cosmos_llm"+. The notification's payload is the event's
      # {Event#to_h} payload with symbol keys, plus +:context+ and
      # +:timestamp_ms+, so plain
      # Rails subscribers read +payload[:model]+. {#subscribe} rebuilds the
      # {Event} for blocks given here.
      class NotificationsAdapter
        # @param notifier [#instrument, #subscribe, #unsubscribe]
        def initialize(notifier)
          @notifier = notifier
        end

        # @param pattern [String, Regexp, nil]
        # @yieldparam event [Event]
        # @return [Object] the notifier's subscription
        def subscribe(pattern = nil, &block)
          raise ArgumentError, 'subscribe needs a block' unless block

          @notifier.subscribe(/\.#{NAMESPACE}\z/o) do |full_name, _start, _finish, _id, payload|
            name = full_name.to_s.delete_suffix(".#{NAMESPACE}")
            next unless PAYLOADS.key?(name) && Instrumentation.match?(pattern, name)

            block.call(rebuild(name, payload))
          end
        end

        # @param handle [Object]
        def unsubscribe(handle) = @notifier.unsubscribe(handle)

        # @param name [String]
        # @return [Boolean]
        def listening?(name)
          inner = @notifier.respond_to?(:notifier) ? @notifier.notifier : nil
          return true unless inner.respond_to?(:listening?)

          inner.listening?("#{name}.#{NAMESPACE}")
        end

        # @param event [Event]
        def publish(event)
          payload = event.payload.to_h.transform_keys(&:to_sym)
          payload[:context] = event.context unless event.context.empty?
          payload[:timestamp_ms] = event.timestamp_ms if event.timestamp_ms
          @notifier.instrument("#{event.name}.#{NAMESPACE}", payload)
        rescue StandardError => e
          Instrumentation.subscriber_failed(event, e)
        end

        private

        def rebuild(name, payload)
          payload = (payload || {}).to_h
          Event.new(name: name, timestamp_ms: payload[:timestamp_ms], context: payload[:context] || {},
                    payload: PAYLOADS.fetch(name).from_h(payload))
        end
      end
    end
  end
end
