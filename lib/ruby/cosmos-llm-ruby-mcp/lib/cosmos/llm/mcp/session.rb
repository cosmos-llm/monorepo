# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module MCP
      # One live connection to a server, over a transport: the +initialize+
      # handshake, numbered requests, pagination, and what the server sends
      # on its own.
      #
      # It answers the server's +ping+ and refuses every other request it
      # sends (sampling, elicitation, roots) with +method not found+: we
      # declare no client capabilities. Progress notifications go to the
      # block of the call that asked for them; +tools/list_changed+ and log
      # messages go to +on_notification+.
      class Session
        # The protocol version we ask for.
        PROTOCOL_VERSION = '2025-06-18'

        # Versions we accept from a server, newest first.
        SUPPORTED_VERSIONS = [PROTOCOL_VERSION, '2025-03-26', '2024-11-05'].freeze

        # Seconds a request waits when no timeout is given.
        DEFAULT_TIMEOUT = 60

        # @return [Object] the transport
        attr_reader :transport
        # @return [String, nil] the version the server chose
        attr_reader :protocol_version
        # @return [Hash] the server's +serverInfo+
        attr_reader :server_info
        # @return [Hash] the server's +capabilities+
        attr_reader :capabilities
        # @return [String, nil] the server's +instructions+
        attr_reader :instructions

        # @param transport [Object] see {Transport}
        # @param timeout [Numeric] seconds per request
        # @param client_info [Hash] our +clientInfo+
        # @param on_notification [#call, nil] gets +(method, params)+
        def initialize(transport, timeout: DEFAULT_TIMEOUT, client_info: nil, on_notification: nil)
          @transport = transport
          @timeout = timeout
          @client_info = client_info || { 'name' => 'cosmos-llm-mcp', 'version' => VERSION }
          @on_notification = on_notification
          @next_id = 0
          @progress = {}
          @lock = Mutex.new
          @capabilities = {}
          @server_info = {}
        end

        # Connects and runs the handshake.
        #
        # @return [self]
        # @raise [ConnectionError, ProtocolError, RpcError]
        def open
          @transport.open { |message| incoming(message) }
          result = request('initialize', { 'protocolVersion' => PROTOCOL_VERSION, 'capabilities' => {},
                                           'clientInfo' => @client_info })
          agree(result)
          @transport.notify(JsonRpc.notification('notifications/initialized'))
          self
        rescue StandardError
          @transport.close
          raise
        end

        # Sends one request and returns its result.
        #
        # @param method [String]
        # @param params [Hash, nil]
        # @param timeout [Numeric, nil] seconds; the session's when nil
        # @return [Hash]
        # @raise [RpcError] when the server answers with an error
        def request(method, params = nil, timeout: nil)
          id = @lock.synchronize { @next_id += 1 }
          reply = send_request(JsonRpc.request(id, method, params), timeout || @timeout)
          raise RpcError.from_h(reply['error']) if reply.key?('error')
          raise ProtocolError, "#{method} reply has no result" unless reply['result'].is_a?(Hash)

          reply['result']
        end

        # Every page of a list method, joined: +tools/list+ gives +tools+.
        #
        # @param method [String]
        # @param key [String] the list in each page
        # @return [Array<Hash>]
        def list(method, key)
          items = []
          cursor = nil
          loop do
            page = request(method, cursor ? { 'cursor' => cursor } : nil)
            items.concat(Array(page[key]))
            cursor = page['nextCursor']
            break if cursor.nil? || cursor.to_s.empty?
          end
          items
        end

        # Calls a tool.
        #
        # @param name [String]
        # @param arguments [Hash]
        # @param timeout [Numeric, nil]
        # @yield [Progress] each progress notification for this call
        # @return [Hash] the +tools/call+ result
        def call_tool(name, arguments, timeout: nil, &on_progress)
          params = { 'name' => name, 'arguments' => arguments }
          token = on_progress && watch_progress(on_progress)
          params['_meta'] = { 'progressToken' => token } if token
          request('tools/call', params, timeout: timeout)
        ensure
          @lock.synchronize { @progress.delete(token) } if token
        end

        # @return [Boolean]
        def alive? = @transport.alive?

        # @return [void]
        def close = @transport.close

        # @return [Boolean] whether the server offers +capability+
        #   (+"tools"+, +"resources"+, +"prompts"+)
        def offers?(capability) = @capabilities.key?(capability.to_s)

        private

        def send_request(message, timeout)
          @transport.request(message, timeout: timeout)
        rescue TimeoutError
          cancel(message['id'])
          raise
        end

        def cancel(id)
          @transport.notify(JsonRpc.notification('notifications/cancelled', 'requestId' => id,
                                                                            'reason' => 'timed out'))
        rescue Error
          nil
        end

        def agree(result)
          version = result['protocolVersion']
          unless SUPPORTED_VERSIONS.include?(version)
            raise ProtocolError, "MCP server speaks protocol #{version.inspect}; " \
                                 "we speak #{SUPPORTED_VERSIONS.join(', ')}"
          end

          @protocol_version = version
          @transport.protocol_version = version if @transport.respond_to?(:protocol_version=)
          @capabilities = result['capabilities'].is_a?(Hash) ? result['capabilities'] : {}
          @server_info = result['serverInfo'].is_a?(Hash) ? result['serverInfo'] : {}
          @instructions = result['instructions']
        end

        def watch_progress(block)
          @lock.synchronize do
            token = "cosmos-#{@next_id + 1}-#{object_id}"
            @progress[token] = block
            token
          end
        end

        # A message the server sent on its own. Returns the reply, if any.
        def incoming(message)
          method = message['method']
          return nil unless method.is_a?(String)
          return answer(message) if message.key?('id')

          params = message['params'].is_a?(Hash) ? message['params'] : {}
          if method == 'notifications/progress'
            progress(params)
          else
            @on_notification&.call(method, params)
          end
          nil
        end

        def answer(message)
          return JsonRpc.result(message['id'], {}) if message['method'] == 'ping'

          JsonRpc.error(message['id'], RpcError::METHOD_NOT_FOUND, "method not supported: #{message['method']}")
        end

        def progress(params)
          block = @lock.synchronize { @progress[params['progressToken']] }
          block&.call(Progress.from_mcp(params))
        end
      end

      # JSON-RPC 2.0 messages, as hashes.
      module JsonRpc
        # @return [Hash]
        def self.request(id, method, params = nil)
          message = { 'jsonrpc' => '2.0', 'id' => id, 'method' => method }
          message['params'] = params if params
          message
        end

        # @return [Hash]
        def self.notification(method, params = nil)
          message = { 'jsonrpc' => '2.0', 'method' => method }
          message['params'] = params if params
          message
        end

        # @return [Hash]
        def self.result(id, result) = { 'jsonrpc' => '2.0', 'id' => id, 'result' => result }

        # @return [Hash]
        def self.error(id, code, message)
          { 'jsonrpc' => '2.0', 'id' => id, 'error' => { 'code' => code, 'message' => message } }
        end
      end

      # A progress notification for a running call: how far it is
      # (+progress+, of +total+ when known) and what it is doing.
      #
      # @example
      #   server.call(:index, path: '.') { |p| puts "#{p.progress}/#{p.total} #{p.message}" }
      Progress = Data.define(:progress, :total, :message) do
        def initialize(progress:, total: nil, message: nil)
          super
        end

        # @param params [Hash] the notification's params
        # @return [Progress]
        def self.from_mcp(params)
          new(progress: params['progress'], total: params['total'], message: params['message'])
        end

        # @return [Hash] string keys, nil fields left out
        def to_h = { 'progress' => progress, 'total' => total, 'message' => message }.compact
      end
    end
  end
end
