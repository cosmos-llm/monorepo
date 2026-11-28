# frozen_string_literal: true

require 'json'
require 'cosmos/llm/errors'

module Cosmos
  module Llm
    # How a {Protocol} reads a failed response: the message, an
    # {ErrorDetail}, and the error class the provider's code or type means.
    # The {Provider} builds the error from these ({Provider#response_error}).
    module ProtocolErrors
      # The message for a failed response: +"<status> Error: <text>"+.
      #
      # @param response [#status, #body]
      # @return [String]
      def error_message(response)
        body = ProtocolErrors.parse_body(response.body)
        text = (body.is_a?(Hash) && error_text(body)) || response.body
        "#{response.status} Error: #{text}"
      end

      # The provider's text in a parsed error body: +error.message+, or
      # +error+ itself when it is a string.
      #
      # @param body [Hash] a parsed error body
      # @return [String, nil]
      def error_text(body)
        err = body['error']
        err.is_a?(Hash) ? err['message'] : (err if err.is_a?(String))
      end

      # What a failed response says, as an {ErrorDetail}: the status, and
      # the +code+, +type+ and +param+ of an +{"error": {...}}+ envelope
      # (OpenAI, Anthropic; Gemini's +error.status+ as the code), plus the
      # provider's text ({#error_text}).
      #
      # @param response [#status, #body]
      # @return [ErrorDetail]
      def error_detail(response)
        raw = response.body
        body = ProtocolErrors.parse_body(raw)
        body = {} unless body.is_a?(Hash)
        err = body['error'].is_a?(Hash) ? body['error'] : {}
        text = error_text(body) || (raw if raw.is_a?(String))
        ErrorDetail.new(status: response.status, code: ProtocolErrors.code_of(err), type: err['type'],
                        message: text, param: err['param'])
      end

      # Error codes and types this protocol's providers send, and the class
      # each one means. A code wins over the status: OpenAI reports an empty
      # balance as a 429 with +insufficient_quota+, which a retry cannot fix.
      #
      # @return [Hash{String => Class<Error>}]
      def error_classes = {}

      # The error class for +detail+, given the class its status chose: the
      # one {#error_classes} names for its code or type, else +klass+. The
      # provider then lets the pattern table refine it
      # ({Failure.refined_class}).
      #
      # @param detail [ErrorDetail]
      # @param klass [Class<Error>]
      # @return [Class<Error>]
      def error_class(detail, klass)
        table = error_classes
        table[detail.code] || table[detail.type] || klass
      end

      # A string error body parsed as JSON, or nil when it is not JSON.
      #
      # @param body [Object]
      # @return [Object]
      def self.parse_body(body)
        return body unless body.is_a?(String)

        JSON.parse(body)
      rescue JSON::ParserError
        nil
      end

      # An error object's code: a string +code+, else Gemini's +status+
      # name (its numeric +code+ is the HTTP status).
      #
      # @param err [Hash]
      # @return [String, nil]
      def self.code_of(err) = err['code'].is_a?(String) ? err['code'] : err['status']
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
