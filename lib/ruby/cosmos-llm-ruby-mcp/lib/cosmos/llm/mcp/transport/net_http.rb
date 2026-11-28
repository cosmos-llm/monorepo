# frozen_string_literal: true

require 'net/http'
require 'openssl'
require 'uri'

module Cosmos
  module Llm
    module MCP
      module Transport
        # The HTTP connection {Http} uses by default: +Net::HTTP+, one
        # connection per request, the body streamed in chunks. Redirects are
        # never followed (+Net::HTTP+ does not), and a proxy is never read
        # from the environment.
        #
        # Any object with the same +request+ method can stand in for it
        # (+Server.url(..., connection:)+), which is how the tests run
        # without a network.
        class NetHttp
          # Errors that mean the endpoint could not be reached.
          NETWORK_ERRORS = [SocketError, SystemCallError, IOError, EOFError, Net::OpenTimeout, Net::ReadTimeout,
                            OpenSSL::SSL::SSLError].freeze

          # @param open_timeout [Numeric] seconds to connect
          def initialize(open_timeout: 10)
            @open_timeout = open_timeout
          end

          # Sends one request.
          #
          # @param verb [Symbol] +:post+ or +:delete+
          # @param uri [URI::HTTP]
          # @param headers [Hash{String=>String}]
          # @param body [String, nil]
          # @param timeout [Numeric, nil] seconds to wait for data
          # @yield [status, headers, chunk] each piece of the body, with the
          #   status and the headers (lowercase names)
          # @return [Array(Integer, Hash)] the status and headers
          # @raise [ConnectionError] when the endpoint cannot be reached
          def request(verb, uri, headers, body = nil, timeout: nil, &on_chunk)
            http = Net::HTTP.new(uri.host, uri.port, nil)
            http.use_ssl = uri.scheme == 'https'
            http.open_timeout = @open_timeout
            http.read_timeout = timeout if timeout
            http.start { |conn| send_request(conn, verb, uri, headers, body, &on_chunk) }
          rescue *NETWORK_ERRORS => e
            raise ConnectionError, "could not reach MCP server at #{uri.host}: #{e.class.name}"
          end

          private

          def send_request(conn, verb, uri, headers, body, &on_chunk)
            req = (verb == :delete ? Net::HTTP::Delete : Net::HTTP::Post).new(uri.request_uri, headers)
            req.body = body if body
            result = nil
            conn.request(req) do |res|
              status = res.code.to_i
              names = res.to_hash.transform_values { |values| values.join(', ') }
              result = [status, names]
              res.read_body { |chunk| on_chunk&.call(status, names, chunk) }
            end
            result
          end
        end
      end
    end
  end
end
