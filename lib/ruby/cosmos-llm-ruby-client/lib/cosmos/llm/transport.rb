# frozen_string_literal: true

require 'faraday'
require 'time'
require 'timeout'
require 'cosmos/llm/errors'
require 'cosmos/llm/cancel_token'

module Cosmos
  module Llm
    # Timeouts and retries for {HttpClient}.
    #
    # Two data-only IRs carry the configuration:
    #
    # - {RetryPolicy} mirrors Rust's +retry_policy::RetryPolicy+ field for
    #   field, with durations in milliseconds (+initial_backoff_ms+, ...), as
    #   the Rust +RunRetryPolicy+ serializes them. The defaults match Rust's.
    # - {Settings} holds the timeouts (seconds, as Faraday takes them) and a
    #   {RetryPolicy}.
    #
    # {Retrier} runs one request under a policy. It retries timeouts,
    # connection failures and the statuses in {RETRY_STATUSES}, honours
    # +Retry-After+ (up to +max_retry_after_ms+), and never replays a request
    # once response bytes of a successful stream have arrived. Sleeping, the
    # clock and randomness are injectable; {.sleeper}, {.clock} and {.random}
    # are the process-wide defaults. The {CancelToken} the request runs under
    # is checked before each attempt and ends a backoff early.
    module Transport # rubocop:disable Metrics/ModuleLength
      # Statuses worth sending again: rate limits and transient server errors
      # (529 is Anthropic's "overloaded").
      RETRY_STATUSES = [429, 500, 502, 503, 504, 529].freeze

      # Jitter modes, as in Rust's +retry_policy::Jitter+.
      JITTERS = %w[full equal none].freeze

      # Faraday errors that mean the request failed in transit.
      FARADAY_ERRORS = [Faraday::TimeoutError, Faraday::ConnectionFailed, Faraday::SSLError].freeze

      # The longest wait, in milliseconds, worth spending on retrying the
      # same model while a fallback model is ready ({.with_fallback_ready}).
      # Providers often ask for a second or two, which costs less than
      # moving to another model; a longer wait goes to the fallback.
      FALLBACK_WAIT_MS = 2_000

      FALLBACK_KEY = :cosmos_llm_fallback_ready
      private_constant :FALLBACK_KEY

      # What the transport knows while a fallback model is ready: the
      # failure categories that would move the request to it, and the
      # longest retry wait to spend on the same model first.
      FallbackReady = Data.define(:categories, :wait_ms) do
        # @param category [Symbol]
        # @return [Boolean] whether a failure of +category+ would fall back
        def accepts?(category) = categories.include?(category)
      end

      class << self
        attr_writer :sleeper, :clock, :random

        # @return [#call] takes seconds (Float) and waits that long
        def sleeper = @sleeper || ->(seconds) { Kernel.sleep(seconds) }

        # @return [#call, nil] the sleeper set with +sleeper=+, nil for the
        #   default (which a {CancelToken} can interrupt)
        def custom_sleeper = @sleeper

        # @return [#call] returns the current +Time+ (read for HTTP-date
        #   +Retry-After+ values)
        def clock = @clock || -> { Time.now }

        # @return [#call] returns a Float in +[0, 1)+ for jitter
        def random = @random || -> { Kernel.rand }

        # Runs the block knowing a fallback model will take a failure of one
        # of +categories+ ({Chat#with_fallbacks}). Meanwhile a timeout or a
        # failed connection in those categories is not retried on the same
        # model, nor a status whose retry wait (the server's +Retry-After+
        # or the backoff) is longer than +wait_ms+. The decision stops with
        # +:fallback_ready+. Fiber-local.
        #
        # @param categories [Array<Symbol>] {Failure::CATEGORIES} names
        # @param wait_ms [Integer]
        # @return [Object] the block's value
        def with_fallback_ready(categories, wait_ms: FALLBACK_WAIT_MS)
          previous = Thread.current[FALLBACK_KEY]
          Thread.current[FALLBACK_KEY] = FallbackReady.new(categories: categories.map(&:to_sym).freeze,
                                                           wait_ms: wait_ms)
          yield
        ensure
          Thread.current[FALLBACK_KEY] = previous
        end

        # @return [FallbackReady, nil] set inside {.with_fallback_ready}
        def fallback_ready = Thread.current[FALLBACK_KEY]

        # The failure category of a retryable status: +:rate_limit+ for a
        # 429, +:server+ for the rest of {RETRY_STATUSES}.
        #
        # @param status [Integer]
        # @return [Symbol]
        def status_category(status) = status == 429 ? :rate_limit : :server

        # The delay a response asks for, from +retry-after-ms+,
        # +Retry-After+ (seconds or an HTTP date) or +RateLimit-Reset+
        # (seconds), in that order.
        #
        # @param headers [Hash, nil] response headers, any key case
        # @param now [Time] compared with an HTTP-date +Retry-After+
        # @return [Integer, nil] milliseconds
        def retry_after_ms(headers, now: clock.call)
          h = (headers || {}).to_h.transform_keys { |k| k.to_s.downcase }
          millis(h['retry-after-ms'], 1) ||
            millis(h['retry-after'], 1000) || http_date_ms(h['retry-after'], now) ||
            millis(h['ratelimit-reset'], 1000)
        end

        private

        def millis(value, scale)
          number = Float(value.to_s.strip, exception: false)
          (number * scale).round if number&.finite? && number >= 0
        end

        def http_date_ms(value, now)
          return nil if value.nil?

          [((Time.httpdate(value.to_s) - now) * 1000).round, 0].max
        rescue ArgumentError
          nil
        end
      end

      # How often to try a request, and how long to wait in between.
      #
      # Mirrors Rust's +retry_policy::RetryPolicy+; see {#to_h} for the JSON
      # shape.
      #
      # @!attribute [r] max_attempts
      #   @return [Integer] attempts in all, the first one included (>= 1)
      # @!attribute [r] initial_backoff_ms
      #   @return [Integer] backoff before the second attempt
      # @!attribute [r] max_backoff_ms
      #   @return [Integer] cap on the computed backoff
      # @!attribute [r] multiplier
      #   @return [Float] growth per attempt (>= 1.0)
      # @!attribute [r] jitter
      #   @return [String] +"full"+, +"equal"+ or +"none"+
      # @!attribute [r] max_retry_after_ms
      #   @return [Integer] longest +Retry-After+ to wait for; a longer one
      #     stops retrying
      RetryPolicy = Data.define(:max_attempts, :initial_backoff_ms, :max_backoff_ms, :multiplier, :jitter,
                                :max_retry_after_ms) do
        # rubocop:disable Metrics/ParameterLists
        def initialize(max_attempts: 3, initial_backoff_ms: 100, max_backoff_ms: 30_000, multiplier: 2.0,
                       jitter: 'full', max_retry_after_ms: 60_000)
          jitter = jitter.to_s
          unless JITTERS.include?(jitter)
            raise ArgumentError, "jitter must be one of #{JITTERS.join(', ')}, got #{jitter.inspect}"
          end

          factor = Float(multiplier)
          super(max_attempts: [Integer(max_attempts), 1].max, initial_backoff_ms: Integer(initial_backoff_ms),
                max_backoff_ms: Integer(max_backoff_ms), multiplier: factor.finite? ? [factor, 1.0].max : 1.0,
                jitter: jitter, max_retry_after_ms: Integer(max_retry_after_ms))
        end
        # rubocop:enable Metrics/ParameterLists

        # @return [RetryPolicy] one attempt, no retries
        def self.none = new(max_attempts: 1)

        # @param hash [Hash] string or symbol keys; missing keys take the defaults
        # @return [RetryPolicy]
        def self.from_h(hash)
          new(**hash.to_h.transform_keys(&:to_sym))
        end

        # @param value [RetryPolicy, Hash, false, nil] +false+ means {.none},
        #   +nil+ the defaults
        # @return [RetryPolicy]
        def self.coerce(value)
          case value
          when RetryPolicy then value
          when nil then new
          when false then none
          when Hash then from_h(value)
          else raise ArgumentError, "cannot use #{value.inspect} as a retry policy"
          end
        end

        # The un-jittered backoff after attempt +attempt+ (counting from 1).
        #
        # @param attempt [Integer]
        # @return [Integer] milliseconds
        def backoff_ms(attempt)
          return [initial_backoff_ms, max_backoff_ms].min if attempt <= 1

          scaled = initial_backoff_ms * (multiplier**(attempt - 1))
          return max_backoff_ms if !scaled.finite? || scaled >= max_backoff_ms

          scaled.round
        end

        # Whether to try again after attempt +attempt+ failed. Pure.
        #
        # @param attempt [Integer] the attempt that just failed, from 1
        # @param retryable [Boolean] whether this failure is worth repeating
        # @param retry_after_ms [Integer, nil] the delay the server asked for
        # @param random [Float] in +[0, 1)+, for the jitter
        # @param fallback_wait_ms [Integer, nil] while a fallback model is
        #   ready, the longest wait worth spending on this one; a longer
        #   delay stops with +:fallback_ready+
        # @return [Decision]
        def decide(attempt:, retryable:, retry_after_ms: nil, random: 0.0, fallback_wait_ms: nil)
          return Decision.stop(:not_retryable) unless retryable
          return Decision.stop(:attempts_exhausted) if attempt >= max_attempts
          return Decision.stop(:delay_too_long) if retry_after_ms && retry_after_ms > max_retry_after_ms

          decision = wait_after(attempt, retry_after_ms, random)
          return Decision.stop(:fallback_ready) if fallback_wait_ms && decision.delay_ms > fallback_wait_ms

          decision
        end

        private

        def wait_after(attempt, retry_after_ms, random)
          return Decision.retry_after(retry_after_ms, honored_retry_after: true) if retry_after_ms

          Decision.retry_after(jittered(backoff_ms(attempt), random), honored_retry_after: false)
        end

        def jittered(backoff, random)
          r = random.is_a?(Numeric) && random.to_f.finite? ? random.to_f.clamp(0.0, 1.0) : 0.0
          case jitter
          when 'full' then (backoff * r).round
          when 'equal' then (backoff * (0.5 + (r * 0.5))).round
          else backoff
          end
        end
      end

      # The outcome of {RetryPolicy#decide}, as Rust's +retry_policy::Decision+.
      #
      # @!attribute [r] type
      #   @return [Symbol] +:retry+ or +:stop+
      # @!attribute [r] delay_ms
      #   @return [Integer, nil] wait before the next attempt
      # @!attribute [r] honored_retry_after
      #   @return [Boolean] the delay came from the server
      # @!attribute [r] stopped_because
      #   @return [Symbol, nil] +:not_retryable+, +:attempts_exhausted+,
      #     +:delay_too_long+, +:stream_started+ (response bytes had
      #     arrived, so replaying would repeat them), +:sent_request_timed_out+
      #     (a non-idempotent request was sent and then timed out, so the
      #     provider may have run, and billed, it already), or
      #     +:fallback_ready+ (a fallback model takes the request instead;
      #     see {Transport.with_fallback_ready})
      Decision = Data.define(:type, :delay_ms, :honored_retry_after, :stopped_because) do
        def self.retry_after(delay_ms, honored_retry_after:)
          new(type: :retry, delay_ms: delay_ms, honored_retry_after: honored_retry_after, stopped_because: nil)
        end

        def self.stop(reason)
          new(type: :stop, delay_ms: nil, honored_retry_after: false, stopped_because: reason)
        end

        def retry? = type == :retry
      end

      # One failed attempt and the wait after it, as Rust's
      # +retry_policy::Attempt+. +error+ is a short description
      # (+"429"+, +"Faraday::ConnectionFailed: ..."+).
      Attempt = Data.define(:number, :error, :backoff_ms, :honored_retry_after)

      # Timeouts and retry policy for one connection.
      #
      # @!attribute [r] timeout
      #   @return [Numeric, nil] seconds to wait on a read (and on the whole
      #     connect, if +open_timeout+ is nil); Faraday's +timeout+
      # @!attribute [r] open_timeout
      #   @return [Numeric, nil] seconds to wait for the connection
      # @!attribute [r] stream_idle_timeout
      #   @return [Numeric, nil] seconds a stream may go without bytes; falls
      #     back to +timeout+
      # @!attribute [r] retry_policy
      #   @return [RetryPolicy]
      Settings = Data.define(:timeout, :open_timeout, :stream_idle_timeout, :retry_policy) do
        def initialize(timeout: 300, open_timeout: 30, stream_idle_timeout: nil, retry_policy: nil)
          super(timeout: timeout, open_timeout: open_timeout, stream_idle_timeout: stream_idle_timeout,
                retry_policy: RetryPolicy.coerce(retry_policy))
        end

        # @param hash [Hash] the {#to_h} shape
        # @return [Settings]
        def self.from_h(hash) = new.merge(hash)

        # @param value [Settings, Hash, nil]
        # @return [Settings]
        def self.coerce(value)
          case value
          when Settings then value
          when nil then new
          when Hash then from_h(value)
          else raise ArgumentError, "cannot use #{value.inspect} as transport settings"
          end
        end

        # Applies the user-facing options: the fields themselves, plus
        # +max_retries:+ (retries after the first attempt), +retry_base:+ and
        # +retry_max:+ (seconds), which set the policy's fields.
        #
        # @param options [Hash] keys from {OPTION_KEYS}
        # @return [Settings]
        # @raise [ArgumentError] for an unknown key
        def merge(options)
          opts = options.to_h.transform_keys(&:to_sym)
          unknown = opts.keys - OPTION_KEYS
          raise ArgumentError, "unknown transport option(s): #{unknown.join(', ')}" unless unknown.empty?

          policy = opts.key?(:retry_policy) ? RetryPolicy.coerce(opts[:retry_policy]) : retry_policy
          with(**opts.slice(:timeout, :open_timeout, :stream_idle_timeout), retry_policy: tune(policy, opts))
        end

        # @return [Numeric, nil] read timeout for a stream
        def stream_read_timeout = stream_idle_timeout || timeout

        # @return [Hash] JSON-ready, the policy nested under +retry_policy+
        def to_h = super.merge(retry_policy: retry_policy.to_h)

        private

        def tune(policy, opts)
          changes = {}
          changes[:max_attempts] = Integer(opts[:max_retries]) + 1 if opts.key?(:max_retries)
          { retry_base: :initial_backoff_ms, retry_max: :max_backoff_ms }.each do |option, field|
            changes[field] = (opts[option] * 1000).round if opts.key?(option)
          end
          changes.empty? ? policy : policy.with(**changes)
        end
      end

      # The option names {Settings#merge} accepts; {Client} takes them out of
      # its options and hands them to the provider.
      OPTION_KEYS = %i[timeout open_timeout stream_idle_timeout retry_policy max_retries retry_base retry_max].freeze

      # Gives a transport error the attempts that led to it.
      module AttemptHistory
        # @return [Array<Attempt>] every attempt, the last one included
        attr_reader :attempts

        # @return [Symbol] see {Decision#stopped_because}
        attr_reader :stopped_because

        # @api private
        def record_attempts(attempts, stopped_because)
          @attempts = attempts.freeze
          @stopped_because = stopped_because
          self
        end
      end

      # Runs a request under a {RetryPolicy}.
      #
      # The block makes one attempt and returns an {HttpClient::Response}, or
      # raises one of {FARADAY_ERRORS}. A response whose status is not in
      # {RETRY_STATUSES} is returned at once. When the policy gives up, the
      # last response is returned (the provider raises for its status), or
      # the last transport failure is raised as {Cosmos::Llm::TimeoutError}
      # or {Cosmos::Llm::ConnectionError}, with {AttemptHistory}.
      class Retrier
        # @return [#call, nil] called with +(attempt, decision)+ after each
        #   failed attempt ({Attempt}, {Decision}), the last one included;
        #   {HttpClient} sends a +retry_decided+ event from it
        attr_writer :on_attempt

        # @param policy [RetryPolicy]
        # @param retry_delay [#call, nil] +(headers, now) -> ms or nil+;
        #   defaults to {Transport.retry_after_ms}
        # @param sleeper [#call, nil] defaults to {Transport.sleeper}
        # @param clock [#call, nil] defaults to {Transport.clock}
        # @param random [#call, nil] defaults to {Transport.random}
        def initialize(policy, retry_delay: nil, sleeper: nil, clock: nil, random: nil)
          @policy = policy
          @retry_delay = retry_delay || ->(headers, now) { Transport.retry_after_ms(headers, now: now) }
          @sleeper = sleeper
          @clock = clock
          @random = random
        end

        # @param replayable [#call] asked after a failure; +false+ once the
        #   attempt's bytes have reached the caller
        # @param idempotent [Boolean] +false+ for a request that must not be
        #   sent twice: after a read or write timeout the server may already
        #   have acted on it, so only failures before the request went out
        #   (connect errors, open timeouts, TLS) and retryable statuses are
        #   retried
        # @yieldparam number [Integer] the attempt, from 1
        # @return [HttpClient::Response]
        def run(replayable = -> { true }, idempotent: true)
          attempts = []
          (1..).each do |number|
            response, error = attempt { yield number }
            return response unless error || RETRY_STATUSES.include?(response.status)

            decision = decide(number, response, error, replayable.call, idempotent)
            attempts << record(number, response, error, decision)
            next pause(decision.delay_ms) if decision.retry?
            return response unless error

            raise Transport.failure(error, attempts, decision.stopped_because), cause: nil
          end
        end

        private

        # One attempt, after checking for a cancel ({CancelToken.current}).
        def attempt
          CancelToken.check!
          [yield, nil]
        rescue *FARADAY_ERRORS => e
          [nil, e]
        end

        def decide(number, response, error, replayable, idempotent)
          return Decision.stop(:stream_started) unless replayable
          return Decision.stop(:sent_request_timed_out) if !idempotent && Transport.sent_and_timed_out?(error)

          return Decision.stop(:fallback_ready) if error && fallback_takes?(Transport.failure_category(error))

          policy_decision(number, response)
        end

        def policy_decision(number, response)
          delay = response && @retry_delay.call(response.headers, (@clock || Transport.clock).call)
          @policy.decide(attempt: number, retryable: true, retry_after_ms: delay,
                         random: (@random || Transport.random).call, fallback_wait_ms: fallback_wait_ms(response))
        end

        # While a fallback would take this status, the longest wait to spend
        # on the same model.
        def fallback_wait_ms(response)
          Transport.fallback_ready.wait_ms if response && fallback_takes?(Transport.status_category(response.status))
        end

        def fallback_takes?(category) = Transport.fallback_ready&.accepts?(category) || false

        # Waits out a backoff; a cancel ({CancelToken.current}) ends the
        # wait at once and raises {CancelledError}, so no attempt follows.
        def pause(delay_ms) = CancelToken.pause(delay_ms / 1000.0, sleeper: @sleeper || Transport.custom_sleeper)

        def record(number, response, error, decision)
          what = error ? "#{error.class}: #{error.message}" : response.status.to_s
          attempt = Attempt.new(number: number, error: what, backoff_ms: decision.delay_ms,
                                honored_retry_after: decision.honored_retry_after)
          @on_attempt&.call(attempt, decision)
          attempt
        end
      end

      class << self
        # The client error for a Faraday transport failure: a timeout (an
        # open timeout included) is {Cosmos::Llm::TimeoutError}, anything
        # else {Cosmos::Llm::ConnectionError}. The Faraday error is not kept
        # as +cause+, since Faraday errors can hold the request.
        #
        # @param error [Faraday::Error]
        # @param attempts [Array<Attempt>]
        # @param stopped_because [Symbol]
        # @return [Cosmos::Llm::TimeoutError, Cosmos::Llm::ConnectionError]
        def failure(error, attempts, stopped_because)
          klass = timeout?(error) ? Cosmos::Llm::TimeoutError : Cosmos::Llm::ConnectionError
          what = klass == Cosmos::Llm::TimeoutError ? 'request timed out' : 'connection failed'
          message = "#{what} after #{attempts.size} attempt(s) (#{stopped_because}): #{error.class}: #{error.message}"
          klass.new(message).extend(AttemptHistory).record_attempts(attempts, stopped_because)
        end

        # Whether +error+ is a timeout that happened after the request was
        # written, or while writing it, as opposed to one while connecting.
        #
        # @param error [Exception, nil]
        # @return [Boolean]
        def sent_and_timed_out?(error)
          return false unless error && timeout?(error)

          wrapped = error.respond_to?(:wrapped_exception) ? error.wrapped_exception : nil
          !(defined?(::Net::OpenTimeout) && wrapped.is_a?(::Net::OpenTimeout))
        end

        # @param error [Exception] a Faraday transport failure
        # @return [Symbol] +:timeout+ or +:network+, the category of the
        #   client error {.failure} raises for it
        def failure_category(error) = timeout?(error) ? :timeout : :network

        private

        def timeout?(error)
          return true if error.is_a?(Faraday::TimeoutError)

          wrapped = error.respond_to?(:wrapped_exception) ? error.wrapped_exception : nil
          wrapped.is_a?(::Timeout::Error) || wrapped.is_a?(Errno::ETIMEDOUT)
        end
      end
    end
  end
end
