# frozen_string_literal: true

# The errors the client raises.
#
# Two roots:
#
# - {Cosmos::Llm::Error} is for requests a provider was asked to run and
#   could not: an HTTP error status, a mid-stream error event, a timeout or
#   a dropped connection, a reply that cannot be read. +rescue
#   Cosmos::Llm::Error+ therefore means "the remote side failed". The one
#   exception is the pair of checks run before sending
#   ({UnsupportedParameterError}, {UnsupportedOperationError}), which stay
#   under {InvalidRequestError}, since the provider would have rejected the
#   request anyway.
# - {Cosmos::Llm::LocalError} is for problems found without asking a
#   provider: configuration, an unknown provider, an invalid history, an
#   egress policy refusal, a tool waiting for input, a cancellation.
#
# Both include {Cosmos::Llm::AnyError}, so +rescue Cosmos::Llm::AnyError+
# catches everything the gem raises on purpose.
#
# The classes mirror the Rust +CosmosError+ variants; {Failure::VARIANTS}
# maps each one to its variant and failure category.

module Cosmos
  module Llm
    # Included by every error the gem raises: the failure category and Rust
    # variant name of the error, and whether a retry could help. A module,
    # so +rescue Cosmos::Llm::AnyError+ catches both roots.
    #
    # @example
    #   begin
    #     client.complete('Hello')
    #   rescue Cosmos::Llm::AnyError => e
    #     e.failure_category # => :rate_limit
    #   end
    module AnyError
      # The failure category this error's class stands for; see
      # {Failure.classify_error} for one that also reads the message.
      #
      # @return [Symbol] one of {Failure::CATEGORIES}
      def failure_category
        Failure.error_category(self)
      end

      # The matching Rust +CosmosError+ variant name (+"rate_limit"+), for
      # logs and stored verdicts that should not depend on the message.
      #
      # @return [String]
      def variant_name
        Failure.variant_name(self)
      end

      # Whether trying the same request again could succeed, from the class
      # alone, as Rust's +CosmosError::is_retryable+.
      #
      # @return [Boolean]
      def retryable?
        Failure.retryable?(self)
      end
    end

    # What a provider's error response says, read by the protocol
    # ({Protocol#error_detail}) and turned into an {Error} by the provider.
    # Data only; the body itself is not kept.
    #
    # - +status+: the HTTP status (nil for a mid-stream error event);
    # - +code+: the provider's error code (OpenAI +error.code+, Gemini
    #   +error.status+);
    # - +type+: the provider's error type (OpenAI and Anthropic +error.type+);
    # - +message+: the provider's own text;
    # - +param+: the offending parameter, when the provider names one.
    ErrorDetail = Data.define(:status, :code, :type, :message, :param) do
      def initialize(status: nil, code: nil, type: nil, message: nil, param: nil)
        str = ->(v) { v.nil? || v.to_s.empty? ? nil : v.to_s.freeze }
        super(status: status&.to_i, code: str.call(code), type: str.call(type), message: str.call(message),
              param: str.call(param))
      end

      # @param hash [Hash] string or symbol keys
      # @return [ErrorDetail]
      def self.from_h(hash)
        new(**members.to_h { |m| [m, hash.key?(m.to_s) ? hash[m.to_s] : hash[m]] })
      end

      # @return [Hash{String => Object}] unset fields left out
      def to_h = super.transform_keys(&:to_s).compact
    end

    # Base class for errors from a provider: the request was sent (or was
    # being sent) and failed.
    #
    # Every instance answers {#status}, {#provider}, {#code}, {#param},
    # {#provider_message} and {#retry_after}, nil where unknown. None of them
    # holds the request body or the API key: the provider's text is scrubbed
    # of the credentials the request carried, and
    # +Cosmos::Llm.configuration.redact_error_messages+ drops it altogether,
    # since providers sometimes echo the prompt back.
    #
    # @example Rescuing all provider failures
    #   begin
    #     client.complete('Hello')
    #   rescue Cosmos::Llm::Error => e
    #     warn "#{e.provider} #{e.status}: #{e.message}"
    #   end
    class Error < StandardError
      include AnyError

      # @return [Integer, nil] the HTTP status
      attr_reader :status
      # @return [String, nil] the provider slug
      attr_reader :provider
      # @return [String, nil] the provider's error code or type
      attr_reader :code
      # @return [String, nil] the parameter the provider objected to
      attr_reader :param
      # @return [String, nil] the provider's own error text (nil when
      #   redacted)
      attr_reader :provider_message
      # @return [Float, nil] seconds the provider asked to wait
      attr_reader :retry_after

      # @param message [String, nil]
      # @param status [Integer, nil]
      # @param provider [String, Symbol, nil]
      # @param code [String, nil]
      # @param param [String, nil]
      # @param provider_message [String, nil]
      # @param retry_after [Numeric, nil] seconds
      def initialize(message = nil, status: nil, provider: nil, code: nil, param: nil, provider_message: nil, # rubocop:disable Metrics/ParameterLists
                     retry_after: nil)
        @status = status
        @provider = provider&.to_s
        @code = code
        @param = param
        @provider_message = provider_message
        @retry_after = retry_after
        super(message)
      end

      # @return [Integer, nil] {#retry_after} in milliseconds
      def retry_after_ms = retry_after && (retry_after * 1000).round

      # A summary for logs and stored verdicts: the class, variant and
      # category, plus the fields that are set. No body, no key.
      #
      # @return [Hash{String => Object}]
      def to_h
        { 'error' => self.class.name, 'variant' => variant_name, 'category' => failure_category.to_s,
          'message' => message, 'status' => status, 'provider' => provider, 'code' => code, 'param' => param,
          'retry_after' => retry_after }.compact
      end

      # Sets {#provider} when nothing has, for errors raised below the
      # provider (the transport's timeouts and connection failures).
      #
      # @api private
      # @param slug [String, Symbol]
      # @return [self]
      def attribute_to(slug)
        @provider ||= slug&.to_s
        self
      end
    end

    # Base class for errors found without asking a provider. Not a
    # {Cosmos::Llm::Error}: +rescue Cosmos::Llm::Error+ does not catch it.
    #
    # @example
    #   begin
    #     Cosmos::Llm.new(:scripted).completion(messages: msgs)
    #   rescue Cosmos::Llm::LocalError => e
    #     warn "fix the setup: #{e.message}"
    #   end
    class LocalError < StandardError
      include AnyError
    end

    # A provider failure that fits no more specific class: an unexpected
    # status (not 4xx or 5xx). Rust: +Api+.
    class APIError < Error; end

    # The provider returned 429. Retryable; {#retry_after} carries the
    # delay the provider asked for when it sent one. Rust: +RateLimit+.
    #
    # @example
    #   rescue Cosmos::Llm::RateLimitError => e
    #     sleep(e.retry_after || 1)
    class RateLimitError < Error; end

    # The API key is missing, invalid or not allowed (401 or 403). Not
    # retryable. Rust: +Authentication+.
    class AuthenticationError < Error; end

    # The account is out of quota or credits: a 402, or a 429 whose code
    # says so (OpenAI's +insufficient_quota+). Not retryable, unlike a
    # {RateLimitError}. Rust: +InsufficientQuota+.
    class InsufficientQuotaError < Error; end

    # The provider rejected the request (a 4xx other than 401, 402, 403 and
    # 429). Not retryable as it is. Rust: +InvalidRequest+.
    class InvalidRequestError < Error; end

    # The request is longer than the model's context window. A caller that
    # trims the conversation can retry. Recognized from the provider's
    # error code (+context_length_exceeded+) or text (+prompt is too
    # long+, ...; see {Failure}). Rust: +ContextLength+.
    class ContextLengthExceededError < InvalidRequestError; end

    # A content filter or safety system blocked the request. Not retryable:
    # the same input meets the same filter. Rust: +ContentFiltered+.
    class ContentFilterError < InvalidRequestError; end

    # The provider says a resource does not exist (404). Rust:
    # +ResourceNotFound+.
    class ResourceNotFoundError < InvalidRequestError; end

    # The model asked for does not exist or is not available to this key: a
    # 404 or 400 whose code or text says so. Rust: +ModelNotFound+.
    class ModelNotFoundError < ResourceNotFoundError; end

    # Raised before any request is sent when it holds an option the
    # provider's wire format has no way to carry, instead of dropping it
    # (see {Protocol#rejected_options}).
    #
    # @example
    #   begin
    #     Cosmos::Llm.new(:google).completion(model: 'gemini-2.5-flash', messages: msgs, seed: 1)
    #   rescue Cosmos::Llm::UnsupportedParameterError => e
    #     e.parameter # => "seed"
    #   end
    class UnsupportedParameterError < InvalidRequestError
      # @return [String] the option that cannot be sent
      attr_reader :parameter

      # @param parameter [String, Symbol]
      # @param provider [String, nil] the provider slug
      # @param operation [Symbol, nil] e.g. +:chat+
      def initialize(parameter, provider: nil, operation: nil)
        @parameter = parameter.to_s
        where = [provider, operation].compact.join(' ')
        super("#{where.empty? ? 'this provider' : where} does not accept #{@parameter}", provider: provider,
                                                                                         param: @parameter)
      end
    end

    # Raised before any request is sent when a {ToolChoice} cannot be
    # honoured: it forces a call (+:required+, or a named tool) and the
    # request offers no tools, or it names a tool the request does not
    # offer. An {InvalidRequestError}, like {UnsupportedParameterError}:
    # the provider would reject the request, or drop the constraint.
    #
    # @example
    #   chat.with_tool_options(choice: :search).ask('hi') # no tool named search
    #   # => raises Cosmos::Llm::InvalidToolChoiceError
    class InvalidToolChoiceError < InvalidRequestError
      # @param message [String]
      # @param provider [String, nil]
      def initialize(message, provider: nil)
        super(message, provider: provider, param: 'tool_choice')
      end
    end

    # Raised before any request is sent when a provider, or the model asked
    # for, cannot do an operation at all: +embed+ on Anthropic, or +embed+
    # with a model the model registry lists as a chat model.
    #
    # It used to be a +NotImplementedError+, which is not a +StandardError+,
    # so a bare +rescue+ missed it. It is an {InvalidRequestError} now, like
    # {UnsupportedParameterError}; code that rescued +NotImplementedError+
    # for these cases should rescue this class.
    #
    # @example
    #   begin
    #     Cosmos::Llm.new(:anthropic).embed(model: 'claude-sonnet-4-6', input: 'hi')
    #   rescue Cosmos::Llm::UnsupportedOperationError => e
    #     [e.provider, e.operation] # => ["anthropic", :embed]
    #   end
    class UnsupportedOperationError < InvalidRequestError
      # @return [Symbol] e.g. +:embed+
      attr_reader :operation
      # @return [String, nil] the model, when the model is the reason
      attr_reader :model

      # @param provider [String, Symbol, nil]
      # @param operation [Symbol, String]
      # @param model [String, nil]
      # @param reason [String, nil] appended to the message
      def initialize(provider:, operation:, model: nil, reason: nil)
        @operation = operation.to_sym
        @model = model
        subject = [provider&.to_s || 'this provider', model && "model #{model}"].compact.join(' ')
        super(["#{subject} does not support #{@operation}", reason].compact.join(': '), provider: provider)
      end
    end

    # Raised before any request is sent when a message holds an attachment
    # (an image, document or audio block) that the provider's wire format,
    # or the model, cannot take, and no attachment converter turned it into
    # text ({Attachment::Converters}). The attachment is never dropped.
    #
    # An {InvalidRequestError}, like {UnsupportedParameterError}: the
    # provider would reject the request anyway.
    #
    # @example
    #   begin
    #     chat.ask('Transcribe this', with: 'memo.mp3') # Anthropic takes no audio
    #   rescue Cosmos::Llm::UnsupportedAttachmentError => e
    #     [e.provider, e.mime_type] # => ["anthropic", "audio/mpeg"]
    #   end
    class UnsupportedAttachmentError < InvalidRequestError
      # @return [String, nil] the attachment's MIME type, when known
      attr_reader :mime_type
      # @return [String, nil] the model, when the model is the reason
      attr_reader :model

      # @param mime_type [String, nil]
      # @param provider [String, Symbol, nil]
      # @param model [String, nil]
      # @param reason [String, nil] appended to the message
      def initialize(mime_type = nil, provider: nil, model: nil, reason: nil)
        @mime_type = mime_type&.to_s
        @model = model&.to_s
        target = [provider&.to_s, model && "model #{model}"].compact.join(' ')
        head = "attachment #{@mime_type || '(type unknown)'} cannot be sent#{" to #{target}" unless target.empty?}"
        super([head, reason].compact.join(': '), provider: provider)
      end
    end

    # The provider failed on its side (5xx). Retryable. Rust: +Server+.
    class ServerError < Error; end

    # The provider is temporarily unavailable (503). Retryable.
    class ServiceUnavailableError < ServerError; end

    # The provider is overloaded (Anthropic's 529 +overloaded_error+).
    # Retryable.
    class OverloadedError < ServerError; end

    # The request timed out. Raised by the transport once its retries are
    # spent; the instance answers +attempts+ and +stopped_because+ (see
    # {Transport::AttemptHistory}). Rust: +Timeout+.
    class TimeoutError < Error; end

    # The request could not reach the provider. Rust: +Network+.
    class NetworkError < Error; end

    # The provider could not be reached: the connection was refused or
    # reset, DNS failed, or TLS failed. Raised by the transport once its
    # retries are spent; the instance answers +attempts+ and
    # +stopped_because+ (see {Transport::AttemptHistory}).
    #
    # @example
    #   begin
    #     client.complete("Hello")
    #   rescue Cosmos::Llm::ConnectionError => e
    #     puts "Unreachable after #{e.attempts.size} attempt(s)"
    #   end
    class ConnectionError < NetworkError; end

    # A stream failed: an error event whose kind could not be told. Rust:
    # +Streaming+.
    class StreamingError < Error; end

    # The provider's reply could not be read. Rust: +InvalidResponse+.
    class InvalidResponseError < Error; end

    # Error raised by {Message#parsed} when a reply's text is not the JSON it
    # was asked for. {#raw} is the text, so it can be logged or shown to the
    # model in a correction turn.
    #
    # @example
    #   begin
    #     reply.parsed
    #   rescue Cosmos::Llm::ParseError => e
    #     e.raw # => "Sure! Here is the JSON: ..."
    #   end
    class ParseError < InvalidResponseError
      # @return [String] the text that did not parse
      attr_reader :raw

      # @param message [String]
      # @param raw [String]
      def initialize(message, raw:)
        @raw = raw
        super(message)
      end
    end

    # A configuration value is missing or invalid. Rust: +Configuration+.
    # A {LocalError}: +rescue Cosmos::Llm::Error+ no longer catches it.
    class ConfigurationError < LocalError; end

    # A {Chat#complete} ran out of tool rounds: the model still asked for
    # tools after the +rounds:+ set with {Chat#with_tool_options}. The
    # transcript stays valid (the last round's results are recorded), so
    # {Chat#complete} carries on from there. A {LocalError}. Rust: the
    # +MaxSteps+ stop, category +:limit_reached+.
    class ToolRoundLimitError < LocalError
      # @return [Integer] the rounds allowed
      attr_reader :rounds

      # @param rounds [Integer]
      def initialize(rounds)
        @rounds = rounds
        super("the model asked for tools after #{rounds} tool rounds (the limit); call complete to carry on, " \
              'or raise the limit with with_tool_options(rounds:)')
      end
    end

    # An attachment could not be read: a missing file, a fetch that failed
    # or was too large, a type that could not be told. A {LocalError}: no
    # provider was asked. Egress refusals raise {Egress::DeniedError}.
    class AttachmentError < LocalError; end

    # The provider name is not recognised. Rust: +UnsupportedProvider+.
    # A {LocalError}.
    class UnsupportedProviderError < LocalError; end

    # The caller stopped the work: {Chat#cancel}, or the {CancelToken} it
    # ran under. A {LocalError}, never retried and never a reason to fall
    # back. Rust: +Cancelled+.
    class CancelledError < LocalError; end
  end
end

require 'cosmos/llm/failure'

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
