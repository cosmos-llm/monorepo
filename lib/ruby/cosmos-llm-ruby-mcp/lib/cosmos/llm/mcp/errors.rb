# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module MCP
      # The root of this gem's errors. A +LocalError+: nothing here is a
      # provider failure.
      class Error < Cosmos::Llm::LocalError; end

      # The server could not be reached, or went away: the process would not
      # start or exited, the HTTP endpoint refused or failed, or a call timed
      # out. {Server#tools} turns this into an outage (its tools are left out
      # for a while) instead of raising.
      class ConnectionError < Error
        # @return [Float, nil] seconds the server asked us to wait
        #   (+Retry-After+), when it said
        attr_reader :retry_after

        # @param message [String]
        # @param retry_after [Numeric, nil]
        def initialize(message, retry_after: nil)
          @retry_after = retry_after&.to_f
          super(message)
        end
      end

      # A request got no answer in time.
      class TimeoutError < ConnectionError; end

      # The HTTP endpoint refused our credentials (401 or 403).
      class AuthenticationError < ConnectionError; end

      # The server answered with something that is not MCP: a line that is
      # not JSON-RPC, a protocol version we do not speak, a reply of the wrong
      # shape.
      class ProtocolError < Error; end

      # The server answered a request with a JSON-RPC error.
      class RpcError < Error
        # JSON-RPC's standard codes.
        PARSE_ERROR = -32_700
        INVALID_REQUEST = -32_600
        METHOD_NOT_FOUND = -32_601
        INVALID_PARAMS = -32_602
        INTERNAL_ERROR = -32_603

        # @return [Integer]
        attr_reader :code
        # @return [Object, nil] the error's +data+
        attr_reader :data

        # @param code [Integer]
        # @param message [String]
        # @param data [Object, nil]
        def initialize(code, message, data = nil)
          @code = code
          @data = data
          super("MCP error #{code}: #{message}")
        end

        # @param error [Hash] a JSON-RPC +error+ member
        # @return [RpcError]
        def self.from_h(error)
          error = {} unless error.is_a?(Hash)
          new(error['code'].to_i, error['message'].to_s, error['data'])
        end
      end

      # A server declares, by +only+, +except+ or +tool+, a tool the server
      # does not have. Raised at connect: it is a mistake in the declaration,
      # not an outage.
      class MissingToolError < Error
        # @return [Array<String>] the declared names the server lacks
        attr_reader :missing

        # @param server [String]
        # @param missing [Array<String>]
        # @param available [Array<String>]
        def initialize(server, missing, available)
          @missing = missing
          super("MCP server #{server} has no tool #{missing.join(', ')} " \
                "(it has: #{available.empty? ? 'none' : available.join(', ')})")
        end
      end
    end
  end
end
