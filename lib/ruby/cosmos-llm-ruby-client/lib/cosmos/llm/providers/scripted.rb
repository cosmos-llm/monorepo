# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/scripted'
require 'cosmos/llm/stream_accumulator'
require 'cosmos/llm/transport'

module Cosmos
  module Llm
    module Providers
      # A provider that answers from a {Scripted::Script} instead of an API:
      # no HTTP, no API key. Registered as +:scripted+.
      #
      # The script is +script:+, or else the one {TestHelper#stub_replies}
      # made active. Everything above the provider runs as it does in
      # production: the client, the egress check, the tool loop, usage
      # sums, streaming through {StreamAccumulator}.
      #
      # - {#completion} returns a {Scripted::Response}.
      # - {#stream} yields {StreamChunk}s cut from the reply (see
      #   {Scripted::Script#chunking}) and returns the {Message} they add up
      #   to, as {Provider#stream} does.
      # - A scripted error that is retryable (rate limit, server, connection)
      #   and fails before anything streamed is retried under the client's
      #   transport retry policy, each retry taking the next step, as the HTTP
      #   transport retries a 429 or a 5xx. The backoffs are recorded on the
      #   script, not slept. A timeout is not retried: the transport does not
      #   replay a POST that may have been sent. +max_retries: 0+ on the client
      #   turns retries off. While a fallback model is ready
      #   ({Chat#with_fallbacks}), a connection failure or a long wait moves
      #   to it instead, as in the HTTP transport.
      #
      # @example
      #   script = Cosmos::Llm::Scripted::Script.new('Hello')
      #   Cosmos::Llm.new(:scripted, script: script).completion(messages: [{ role: 'user', content: 'Hi' }]).text
      #   # => "Hello"
      class Scripted < Cosmos::Llm::Provider
        # Errors the HTTP transport retries (a 429, a 5xx, a failed
        # connection), by class.
        RETRIED = [RateLimitError, ServerError, NetworkError].freeze

        @active = []
        @lock = Mutex.new

        class << self
          # @return [Scripted::Script, nil] the script {TestHelper#stub_replies}
          #   made active last
          def active = @lock.synchronize { @active.last }

          # @api private
          def activate(script) = @lock.synchronize { @active.push(script) } && script

          # @api private
          def deactivate(script)
            @lock.synchronize do
              index = @active.rindex { |s| s.equal?(script) }
              @active.delete_at(index) if index
            end
          end

          def slug = Llm::Scripted::PROVIDER

          def stream? = true

          def renders_messages? = true

          def supports?(operation) = %i[chat stream models].include?(operation)
        end

        # @param script [Scripted::Script, Array, nil] a script, or its steps;
        #   nil reads {.active} at each request
        # @param _options [Hash] ignored, so a client built for another
        #   provider (+resource_name:+, ...) still builds one of these
        def initialize(api_key: nil, base_url: nil, script: nil, **_options)
          super(api_key: api_key, base_url: base_url)
          @script = script.is_a?(Array) ? Llm::Scripted::Script.new(*script) : script
        end

        # @return [Scripted::Script]
        # @raise [ConfigurationError] when there is no script
        def script
          @script || self.class.active ||
            raise(ConfigurationError, 'no script for the scripted provider: pass script:, or call stub_replies')
        end

        def default_api_key = nil

        def default_base_url = nil

        # @param options [Hash, CompletionRequest]
        # @return [Scripted::Response]
        def completion(options)
          request = CompletionRequest.from_options(options)
          step = next_step(request)
          raise step.build if step.is_a?(Llm::Scripted::Fail)

          message = step.is_a?(Message) ? step : accumulate(step.chunks, request)
          Llm::Scripted::Response.new(message)
        end

        # @param options [Hash, CompletionRequest]
        # @yield [StreamChunk] each chunk that carries something
        # @return [Message]
        def stream(options, &block)
          request = CompletionRequest.from_options(options)
          step = next_step(request)
          failure = step.is_a?(Llm::Scripted::Fail) ? step : nil
          step = step.after if failure

          message = accumulate(chunks_of(step), request, &block)
          raise failure.build if failure

          message
        end

        # Scripted replies are whatever the script says, so a schema can
        # always be asked for.
        def structured_output?(_model = nil) = true

        # @return [Array<String>]
        def models = [Llm::Scripted::MODEL]

        def embedding(**)
          raise UnsupportedOperationError.new(provider: self.class.slug, operation: :embed)
        end

        private

        # Takes steps until one is not a retried failure.
        def next_step(request)
          failing = nil
          (1..).each do |attempt|
            CancelToken.check!
            step = script.take(request, failing: failing)
            return step unless step.is_a?(Llm::Scripted::Fail) && !step.mid_stream?

            failing = step.build
            delay = retry_delay(failing, attempt)
            return step unless delay

            script.record_backoff(delay)
          end
        end

        # The backoff before the next attempt, or nil to give up.
        # While a fallback model is ready for the error's category
        # ({Transport.with_fallback_ready}), a connection failure is not
        # retried and a long wait goes to the fallback, as in the HTTP
        # transport.
        def retry_delay(error, attempt)
          return nil unless RETRIED.any? { |klass| error.is_a?(klass) }

          wait = fallback_wait_ms(error)
          return nil if wait && error.is_a?(NetworkError)

          decision = transport.retry_policy.decide(attempt: attempt, retryable: true,
                                                   retry_after_ms: Llm::Failure.retry_after_ms(error),
                                                   random: Transport.random.call, fallback_wait_ms: wait)
          decision.retry? ? decision.delay_ms : nil
        end

        # The fallback's wait when a fallback would take +error+.
        def fallback_wait_ms(error)
          ready = Transport.fallback_ready
          ready.wait_ms if ready&.accepts?(Llm::Failure.error_category(error))
        end

        def chunks_of(step)
          case step
          when nil then []
          when Llm::Scripted::Chunks then step.chunks
          else script.chunks_for(step)
          end
        end

        # Waits the script's interval before a streamed chunk (through the
        # transport's sleeper, when a test set one), then checks for a
        # cancel.
        def pace
          wait(script.interval) if script.interval
          CancelToken.check!
        end

        def wait(seconds)
          sleeper = Transport.custom_sleeper
          sleeper ? sleeper.call(seconds) : sleep(seconds)
        end

        def accumulate(chunks, request)
          acc = StreamAccumulator.new
          chunks.each do |chunk|
            pace if block_given?
            acc.push(chunk)
            yield chunk if block_given? && !chunk.empty?
          end
          acc.to_message(provider: Llm::Scripted::PROVIDER, model: request.model || Llm::Scripted::MODEL)
        end
      end
    end
  end
end
