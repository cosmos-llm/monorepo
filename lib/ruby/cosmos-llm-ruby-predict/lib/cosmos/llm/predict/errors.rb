# frozen_string_literal: true

module Cosmos
  module Llm
    module Predict
      # Base error class for all prediction errors.
      class Error < StandardError; end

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
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
