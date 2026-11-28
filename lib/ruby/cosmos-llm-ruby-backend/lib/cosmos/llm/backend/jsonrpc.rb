# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # JSON-RPC 2.0 messages, one per line, as ACP and the Codex app-server
      # send them over stdio. Mirrors the Rust crate's +jsonrpc+ module.
      #
      # Shared by the ACP client ({Acp::Session}), the Codex app-server
      # driver ({CodexApp}) and the ACP server ({Host::AcpServer}). Incoming
      # messages need no +"jsonrpc"+ field (the Codex app-server omits it);
      # outgoing ones carry it, which every peer accepts.
      #
      # @example
      #   msg = Cosmos::Llm::Backend::JsonRpc.request(7, 'session/new', { 'cwd' => '/repo' })
      #   Cosmos::Llm::Backend::JsonRpc.parse(msg).first # => :request
      module JsonRpc
        # The method does not exist (or the peer does not offer it).
        METHOD_NOT_FOUND = -32_601
        # The request is not valid for the receiver's state.
        INVALID_REQUEST = -32_600
        # The params are wrong.
        INVALID_PARAMS = -32_602
        # The receiver failed while handling the request.
        INTERNAL_ERROR = -32_603

        # A JSON-RPC error object.
        Error = Data.define(:code, :message) do
          def to_s = "#{message} (code #{code})"
        end

        module_function

        # Classifies one message.
        #
        # @return [Array] +[:response, id, result, error]+,
        #   +[:request, id, method, params]+, +[:notification, method, params]+
        #   or +[:other, value]+
        def parse(v)
          return [:other, v] unless v.is_a?(Hash)

          method = v['method'].is_a?(String) ? v['method'] : nil
          id = v['id']
          if method && !id.nil? then [:request, id, method, v['params']]
          elsif method then [:notification, method, v['params']]
          elsif !id.nil? then [:response, id, v['result'], error(v)]
          else [:other, v]
          end
        end

        # @api private
        def error(v)
          e = v['error']
          return nil unless v.key?('error')

          message = Normalize.str(e, 'message') || JSON.generate(e)
          Error.new(code: Normalize.int(e, 'code') || 0, message: message)
        end

        # @return [Hash] a request
        def request(id, method, params) = { 'jsonrpc' => '2.0', 'id' => id, 'method' => method, 'params' => params }

        # @return [Hash] a notification
        def notification(method, params) = { 'jsonrpc' => '2.0', 'method' => method, 'params' => params }

        # @return [Hash] a successful response
        def response(id, result) = { 'jsonrpc' => '2.0', 'id' => id, 'result' => result }

        # @return [Hash] an error response
        def error_response(id, code, message)
          { 'jsonrpc' => '2.0', 'id' => id, 'error' => { 'code' => code, 'message' => message } }
        end
      end
    end
  end
end
