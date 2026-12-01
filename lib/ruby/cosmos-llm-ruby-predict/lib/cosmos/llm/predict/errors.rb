# frozen_string_literal: true

module Cosmos
  module Llm
    # The errors a prediction raises, and whether a retry could help
    # ({Predict.retryable?}).
    module Predict
      # Base error class for all prediction errors.
      #
      # Every one answers {#retryable?} and {#retry_after}, as
      # {Cosmos::Llm::Predict.retryable?} decides them.
      class Error < StandardError
        # Whether running the same call again could succeed.
        #
        # @return [Boolean]
        def retryable?
          Cosmos::Llm::Predict.retryable?(self)
        end

        # Seconds the failing party asked to wait before a retry, if any.
        #
        # @return [Numeric, nil]
        def retry_after
          Cosmos::Llm::Predict.retry_after(self)
        end
      end

      # A model error that says whether it is worth retrying. Mirrors the
      # Rust +ClassifiedError+.
      #
      # A model that is not a +Cosmos::Llm::Client+ (an installed agent CLI,
      # a local model) raises this, or raises it with the original error as
      # its +cause+, to keep its classification readable through
      # {Predict.retryable?}. Any error that answers +retryable?+ (and
      # optionally +retry_after+) is read the same way, so a model's own
      # error class can carry the answer instead.
      #
      # @example
      #   raise Cosmos::Llm::Predict::ClassifiedError.permanent('usage limit reached')
      #   Cosmos::Llm::Predict::ClassifiedError.transient('crashed', retry_after: 3)
      class ClassifiedError < Error
        # @return [Exception, nil] the error classified, when one was given
        attr_reader :error

        # @param error [Exception, String] the error, or a message
        # @param retryable [Boolean] whether running the same call again
        #   could succeed
        # @param retry_after [Numeric, nil] seconds to wait before retrying
        def initialize(error, retryable:, retry_after: nil)
          @error = error.is_a?(Exception) ? error : nil
          @retryable = retryable ? true : false
          @retry_after = retry_after
          super(error.is_a?(Exception) ? error.message : error.to_s)
        end

        # An error that retrying will not fix.
        #
        # @return [ClassifiedError]
        def self.permanent(error, retry_after: nil)
          new(error, retryable: false, retry_after: retry_after)
        end

        # An error that retrying may fix.
        #
        # @return [ClassifiedError]
        def self.transient(error, retry_after: nil)
          new(error, retryable: true, retry_after: retry_after)
        end

        # @return [Boolean]
        def retryable?
          @retryable
        end

        # @return [Numeric, nil]
        attr_reader :retry_after
      end

      # Raised when an adapter cannot extract the signature's output fields from
      # a model response.
      #
      # Carries the raw completion text so callers can log what actually came
      # back, which is usually the fastest way to see why parsing failed.
      class ParseError < Error
        # @return [String] the raw model output that could not be parsed
        attr_reader :completion

        # @return [Class, nil] the signature being parsed against
        attr_reader :signature

        # @param message [String] the error message
        # @param completion [String] the raw model output
        # @param signature [Class, nil] the signature being parsed against
        def initialize(message, completion: '', signature: nil)
          @completion = completion.to_s
          @signature = signature
          super(message)
        end
      end

      # Raised when a prediction is asked for a field its signature does not
      # declare.
      class UnknownFieldError < Error; end

      # Raised when a module is constructed with an invalid configuration.
      class ConfigurationError < Error; end

      # Raised when the reply was cut off by the output token limit
      # (+finish_reason+ +length+, +max_tokens+, ...).
      #
      # Not retried as a parse failure and never cached: asking again with the
      # same limit would cut it off again. Raise +max_tokens+ instead. Mirrors
      # the Rust +PredictError::Truncated+.
      class TruncatedError < Error
        # @return [Integer, nil] the +max_tokens+ the request set
        attr_reader :max_tokens

        # @return [String] the partial reply, verbatim
        attr_reader :completion

        # @return [Cosmos::Llm::Usage, nil] what the cut-off call used
        attr_reader :usage

        # @param max_tokens [Integer, nil] the request's limit
        # @param completion [String] the partial reply
        # @param usage [Cosmos::Llm::Usage, nil] the call's usage
        def initialize(max_tokens: nil, completion: '', usage: nil)
          @max_tokens = max_tokens
          @completion = completion.to_s
          @usage = usage
          limit = max_tokens ? "max_tokens #{max_tokens}" : "the provider's default limit"
          super("the model's reply was cut off at the token limit (#{limit})")
        end
      end

      # Raised when the provider withheld the reply or the model declined to
      # give one (+finish_reason+ +content_filter+, +refusal+, +SAFETY+, ...).
      #
      # Not retried as a parse failure and never cached. Mirrors the Rust
      # +PredictError::Refused+.
      class RefusedError < Error
        # @return [String] the finish reason the provider reported, verbatim
        attr_reader :reason

        # @return [Cosmos::Llm::Usage, nil] what the refused call used
        attr_reader :usage

        # @param reason [String] the finish reason
        # @param usage [Cosmos::Llm::Usage, nil] the call's usage
        def initialize(reason:, usage: nil)
          @reason = reason.to_s
          @usage = usage
          super("the model refused to answer (finish_reason '#{@reason}')")
        end
      end

      # Errors no retry can fix: the same request gets the same answer, or
      # the setup is wrong.
      NOT_RETRYABLE = [TruncatedError, RefusedError, ConfigurationError, UnknownFieldError].freeze

      # Whether running the same call again could succeed, for any error a
      # prediction raised. Mirrors the Rust +PredictError::is_retryable+:
      #
      # - a model error (anything the client raised, or a {Predict::Error}
      #   with a cause) defers to the first {ClassifiedError}, or other error
      #   that answers +retryable?+ (every +Cosmos::Llm::AnyError+), in its
      #   cause chain, so an exhausted quota, bad credentials or an unknown
      #   model are not retried. A model error with neither is assumed
      #   transient;
      # - {ParseError} is retryable: the reply was malformed, and another
      #   sample may not be;
      # - {TruncatedError} and {RefusedError} are not: the same request gets
      #   the same answer. Neither are {ConfigurationError},
      #   {UnknownFieldError} or a signature error.
      #
      # @param error [Exception]
      # @return [Boolean]
      # @example
      #   Cosmos::Llm::Predict.retryable?(RuntimeError.new('connection reset')) # => true
      #   Cosmos::Llm::Predict.retryable?(Cosmos::Llm::Predict::ConfigurationError.new('no model')) # => false
      def self.retryable?(error)
        return true if error.is_a?(ParseError)
        return false if NOT_RETRYABLE.any? { |k| error.is_a?(k) } || signature_error?(error)

        found = classified(error)
        found ? found.first : true
      end

      # Seconds the failing party asked to wait before a retry (an HTTP
      # +Retry-After+), found the same way as {.retryable?}.
      #
      # @param error [Exception]
      # @return [Numeric, nil]
      def self.retry_after(error)
        return nil if error.is_a?(ParseError) || NOT_RETRYABLE.any? { |k| error.is_a?(k) }

        classified(error)&.last
      end

      # What the first classified error in +error+'s cause chain says.
      #
      # @return [Array(Boolean, Numeric), nil] retryable and retry_after
      # @api private
      def self.classified(error)
        seen = {}.compare_by_identity
        while error && !seen.key?(error)
          seen[error] = true
          return [error.retryable?, error.retry_after] if error.is_a?(ClassifiedError)
          if !error.is_a?(Error) && error.respond_to?(:retryable?)
            return [error.retryable? == true, error.respond_to?(:retry_after) ? error.retry_after : nil]
          end

          error = error.cause
        end
        nil
      end

      # @api private
      def self.signature_error?(error)
        defined?(Cosmos::Llm::Signature::Error) && error.is_a?(Cosmos::Llm::Signature::Error)
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
