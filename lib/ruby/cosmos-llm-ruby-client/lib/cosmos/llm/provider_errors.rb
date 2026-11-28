# frozen_string_literal: true

require 'uri'
require 'cosmos/llm/errors'
require 'cosmos/llm/instrumentation'

module Cosmos
  module Llm
    # How a {Provider} turns a failed response, or an error event in a
    # stream, into the {Error} it raises.
    #
    # The class comes from the protocol's error code table
    # ({ProtocolErrors#error_classes}), else the status
    # ({Provider#error_class_for}); then the shared pattern table may refine
    # a generic one ({Failure.refined_class}): a 400 saying the prompt is too
    # long becomes a {ContextLengthExceededError}, a 404 about a model a
    # {ModelNotFoundError}. The error carries the status, the provider slug,
    # the provider's code and the +Retry-After+ delay. Its text is scrubbed
    # of the credentials this provider sends, and
    # +Cosmos::Llm.configuration.redact_error_messages+ keeps only the
    # status, slug and code. Nothing of the request is kept.
    #
    # @api private
    module ProviderErrors
      private

      # @param response [HttpClient::Response]
      # @param protocol [Protocol]
      # @return [Error]
      def response_error(response, protocol)
        detail = protocol.error_detail(response)
        klass = protocol.error_class(detail, error_class_for(response.status))
        message = klass == APIError ? "Unexpected response code: #{response.status}" : protocol.error_message(response)
        build_error(klass, detail, message, retry_after: retry_after_seconds(response))
      end

      # The error for a mid-stream error object: the class its code or type
      # names, else the one its numeric +code+ or +type+ / +status+ name
      # implies, refined by its text.
      #
      # @param protocol [Protocol]
      # @param error [Hash]
      # @return [Error]
      def stream_error(protocol, error)
        error = { 'message' => error.to_s } unless error.is_a?(Hash)
        code = error['code']
        detail = ErrorDetail.new(status: (code if code.is_a?(Integer)), code: ProtocolErrors.code_of(error),
                                 type: error['type'], message: error['message'] || error.to_s,
                                 param: error['param'])
        klass = protocol.error_class(detail, stream_error_class(error))
        build_error(klass, detail, "Stream error: #{detail.message}")
      end

      # The error class for a mid-stream error object, from its numeric
      # +code+ or its +type+ / +status+ name.
      def stream_error_class(error)
        code = error['code']
        return error_class_for(code) if code.is_a?(Integer) && code >= 400

        name = [error['type'], error['status'], code].join(' ').downcase
        status = STREAM_ERROR_STATUSES.find { |pattern, _| pattern.match?(name) }&.last
        status ? error_class_for(status) : StreamingError
      end

      # Error names providers send mid-stream, and the status each means.
      STREAM_ERROR_STATUSES = [
        [/rate_limit|resource_exhausted|too_many/, 429],
        [/authentication|unauthenticated|permission/, 401],
        [/overloaded|server_error|api_error|internal|unavailable/, 500],
        [/invalid_request|invalid_argument|not_found/, 400]
      ].freeze

      # Builds the error to raise: the class refined by the (scrubbed)
      # text, and the detail's fields.
      def build_error(klass, detail, message, retry_after: nil)
        message = scrub_credentials(message)
        klass = Failure.refined_class(klass, message)
        code = detail.code || detail.type
        return redacted_error(klass, detail, code, retry_after) if redact_error_messages?

        klass.new(message, status: detail.status, provider: slug, code: code, param: detail.param,
                           provider_message: detail.message && scrub_credentials(detail.message),
                           retry_after: retry_after)
      end

      # The error with only the status, provider and code in its message.
      def redacted_error(klass, detail, code, retry_after)
        message = ["#{detail.status} Error:", slug, code].compact.join(' ')
        klass.new(message, status: detail.status, provider: slug, code: code, param: detail.param,
                           retry_after: retry_after)
      end

      # +text+ with every credential this provider sends (auth headers,
      # query keys) replaced, as the body logger does.
      def scrub_credentials(text)
        url = "#{@base_url}?#{URI.encode_www_form(query_params(:chat))}"
        Instrumentation::BodyFilter.new(headers: headers(:chat), url: url, redactor: nil).filter(text.to_s)
      rescue StandardError
        text.to_s
      end

      # The delay a response asks for, in seconds, from its headers
      # ({Provider#retry_delay_ms}).
      def retry_after_seconds(response)
        headers = (response.headers if response.respond_to?(:headers)) || {}
        ms = retry_delay_ms(headers, Time.now)
        ms && (ms / 1000.0)
      end

      # @return [Boolean] +redact_error_messages+ of this provider's
      #   configuration (its context's), else the current one
      def redact_error_messages?
        config = respond_to?(:configuration, true) ? configuration : Cosmos::Llm.current_configuration
        config.respond_to?(:redact_error_messages) && config.redact_error_messages ? true : false
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
