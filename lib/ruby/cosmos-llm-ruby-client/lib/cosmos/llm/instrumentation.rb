# frozen_string_literal: true

require 'cosmos/llm/instrumentation/events'
require 'cosmos/llm/instrumentation/bus'
require 'cosmos/llm/instrumentation/log'
require 'cosmos/llm/instrumentation/hooks'

module Cosmos
  # See {Cosmos::Llm::Instrumentation} for the event bus and the logger.
  module Llm
    # Events for every request, retry, tool call and chat, and a logger.
    #
    # The client sends {Event}s to {Cosmos::Llm.instrumenter}: a built-in
    # {Bus}, or a {NotificationsAdapter} over +ActiveSupport::Notifications+
    # when that is loaded (as +"request.cosmos_llm"+, ...). Each event's
    # payload is a data-only IR from {PAYLOADS}:
    #
    # | Event           | Sent by                          | Payload            |
    # |-----------------|----------------------------------|--------------------|
    # | +request+       | {Client}, after each request     | {RequestEvent}     |
    # | +usage+         | {Client}, after +request+        | {UsageEvent}       |
    # | +retry_decided+ | {HttpClient}, per failed attempt | {RetryEvent}       |
    # | +tool_call+     | {Chat}, per tool it ran          | {ToolCallEvent}    |
    # | +tool_calls_capped+ | {Chat}, +Tool::Loop+, per capped reply | {ToolCallsCappedEvent} |
    # | +context_trimmed+ | {Chat}, per request its budget cut | {ContextTrimmedEvent} |
    # | +chat+          | {Chat#complete}                  | {ChatEvent}        |
    # | +fallback+      | {Chat}, per fallback (-1062)     | {FallbackEvent}    |
    # | +cancelled+     | {Chat}, per cancelled verb       | {CancelledEvent}   |
    # | +prompt_digest+ | {Chat#report_prompt_digest}, {Chat#with_prompt_plan} | {PromptDigestEvent}|
    # | +timeline+      | +Tool::Loop+, as a run ends      | {TimelineEvent}    |
    #
    # **No content by default.** Payloads hold names, counts, sizes,
    # statuses, durations and error class names: never messages, tool
    # inputs or results, error messages, headers or URLs beyond the host.
    # Bodies reach only the logger, only with +config.log_bodies+, and
    # through a {BodyFilter}.
    #
    # Events sent inside a {Chat} carry +chat_id+ and +turn+ in
    # {Event#context}.
    #
    # @example Subscribe
    #   Cosmos::Llm.subscribe('usage') { |event| meter.add(event.payload.usage.total_tokens) }
    #   Cosmos::Llm.subscribe(/request|retry/) { |event| puts event.to_h }
    #
    # @example Log
    #   Cosmos::Llm.configure do |config|
    #     config.logger = Logger.new($stderr)
    #     config.log_level = :debug
    #     config.log_bodies = true # request and response bodies, credentials scrubbed
    #   end
    module Instrumentation
      CONTEXT_KEY = :cosmos_llm_instrumentation_context
      private_constant :CONTEXT_KEY

      class << self
        # @return [Bus, NotificationsAdapter, #publish] where events go
        def instrumenter
          @instrumenter ||= default_instrumenter
        end

        # @param value [#publish, #subscribe, nil] +nil+ picks the default again
        attr_writer :instrumenter

        # Sends an event when something listens for it: a subscriber, or
        # the logger at the event's level. The block builds the payload
        # and runs only then.
        #
        # @param name [String]
        # @yieldreturn [Data] the payload IR
        # @return [Event, nil] the event sent
        def emit(name)
          name = name.to_s
          listening = listening?(name)
          return nil unless listening || logger

          event = Event.new(name: name, payload: yield, timestamp_ms: now_ms, context: context)
          instrumenter.publish(event) if listening
          Log.event(event)
          event
        rescue StandardError => e
          subscriber_failed(event || name, e)
          nil
        end

        # @param name [String]
        # @return [Boolean] whether a subscriber or the logger would see +name+
        def wanted?(name) = !logger.nil? || listening?(name.to_s)

        # @param name [String]
        # @return [Boolean] whether a subscriber wants +name+
        def listening?(name)
          inst = instrumenter
          !inst.respond_to?(:listening?) || inst.listening?(name)
        end

        # Runs the block with +fields+ added to the {Event#context} of every
        # event sent from this fiber in the meantime.
        #
        # @param fields [Hash]
        # @return [Object] the block's value
        def with_context(**fields)
          previous = Thread.current[CONTEXT_KEY]
          Thread.current[CONTEXT_KEY] = (previous || {}).merge(fields.transform_keys(&:to_s)).freeze
          yield
        ensure
          Thread.current[CONTEXT_KEY] = previous
        end

        # @return [Hash{String => Object}] the current context
        def context = Thread.current[CONTEXT_KEY] || {}

        # Runs the block with +context+ (another thread's {.context}) as
        # this fiber's context: how a tool call run on a worker thread
        # keeps the +chat_id+ and +turn+ of the chat that started it.
        #
        # @param context [Hash{String => Object}]
        # @return [Object] the block's value
        def carrying(context)
          previous = Thread.current[CONTEXT_KEY]
          Thread.current[CONTEXT_KEY] = context.empty? ? nil : context
          yield
        ensure
          Thread.current[CONTEXT_KEY] = previous
        end

        # Times the block.
        #
        # @return [Array(Object, Integer)] the block's value and milliseconds
        def timed
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          value = yield
          [value, elapsed_ms(start)]
        end

        # @param start [Float] a +CLOCK_MONOTONIC+ reading
        # @return [Integer]
        def elapsed_ms(start)
          ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000).round
        end

        # Reports a subscriber (or an emit) that raised, without the
        # exception's message, which may hold what the subscriber saw.
        #
        # @api private
        def subscriber_failed(event, error)
          name = event.respond_to?(:name) ? event.name : event.to_s
          message = "cosmos-llm: a #{name} event subscriber raised #{error.class}"
          logger ? log(:warn, message) : Kernel.warn(message)
        end

        # Forgets the instrumenter, so the next {.instrumenter} builds the
        # default again. For tests.
        def reset!
          @instrumenter = nil
          Thread.current[CONTEXT_KEY] = nil
        end

        private

        def default_instrumenter
          if defined?(::ActiveSupport::Notifications)
            NotificationsAdapter.new(::ActiveSupport::Notifications)
          else
            Bus.new
          end
        end

        def now_ms = (Time.now.to_f * 1000).round
      end
    end

    class << self
      # @see Instrumentation.instrumenter
      def instrumenter = Instrumentation.instrumenter

      # @param value [#publish, #subscribe, nil]
      def instrumenter=(value)
        Instrumentation.instrumenter = value
      end

      # Subscribes to events on {.instrumenter}.
      #
      # @param pattern [String, Regexp, nil] an event name, a Regexp over
      #   names, or nil for every event
      # @yieldparam event [Instrumentation::Event]
      # @return [Object] a handle for {.unsubscribe}
      def subscribe(pattern = nil, &block) = instrumenter.subscribe(pattern, &block)

      # @param handle [Object] what {.subscribe} returned
      def unsubscribe(handle) = instrumenter.unsubscribe(handle)
    end
  end
end
