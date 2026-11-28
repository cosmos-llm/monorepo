# frozen_string_literal: true

require 'ipaddr'
require 'json'
require 'uri'
require 'cosmos/llm'

module Cosmos
  module Llm
    module MCP
      module Transport
        # MCP's Streamable HTTP transport: each message is a POST to one
        # endpoint, answered by JSON or by a +text/event-stream+ whose events
        # carry the reply and any notifications sent before it.
        #
        # - **HTTPS only**, except on a loopback host (+localhost+,
        #   +127.0.0.0/8+, +::1+).
        # - **No redirects.** A 3xx is a {ConnectionError}.
        # - **Egress.** Before every request the +egress_policy+
        #   (+Cosmos::Llm::Egress::Policy+, route +:mcp+, no model) is checked
        #   against the endpoint URL; a denial raises
        #   +Cosmos::Llm::Egress::DeniedError+ and nothing is sent.
        # - **Sessions.** An +Mcp-Session-Id+ the server gives is sent back on
        #   every later request, with +MCP-Protocol-Version+, and the session
        #   is ended with a DELETE on {#close}. A 404 for a session means it
        #   expired: the transport closes, and the server reconnects later.
        # - **Bearer tokens.** +bearer:+ is a String or a callable returning
        #   one. A callable is asked again after a 401 or 403, and the request
        #   retried once with the new token.
        # - +429+ and +503+ are outages, with +Retry-After+ when given.
        #
        # @example
        #   Transport::Http.new(url: 'https://mcp.example.com/mcp', bearer: -> { vault.fetch('mcp') })
        class Http
          # Seconds to wait when no timeout is given.
          DEFAULT_TIMEOUT = 60

          # @return [String] the endpoint
          attr_reader :url
          # @return [String, nil] the server's session id, once it gave one
          attr_reader :session_id
          # @return [String, nil] the version agreed at +initialize+
          attr_accessor :protocol_version

          # @param url [String] the MCP endpoint
          # @param headers [Hash{String=>String}] sent with every request
          # @param bearer [String, #call, nil] an +Authorization: Bearer+ token
          # @param egress_policy [Cosmos::Llm::Egress::Policy, Hash, nil]
          # @param connection [#request, nil] defaults to {NetHttp}
          # @raise [ArgumentError] for a URL that is not HTTPS (or loopback HTTP)
          def initialize(url:, headers: {}, bearer: nil, egress_policy: nil, connection: nil)
            @url = url.to_s
            @uri = URI(@url)
            Http.check_url!(@uri)
            @headers = headers.to_h { |k, v| [k.to_s, v.to_s] }
            @bearer = bearer
            @token = nil
            @egress = Cosmos::Llm::Egress::Policy.coerce(egress_policy)
            @connection = connection || NetHttp.new
            @open = false
          end

          # Whether +uri+ may carry MCP traffic: HTTPS, or HTTP to a loopback
          # host.
          #
          # @param uri [URI::Generic]
          # @return [void]
          # @raise [ArgumentError]
          def self.check_url!(uri)
            raise ArgumentError, "an MCP URL needs a host: #{uri}" unless uri.is_a?(URI::HTTP) && uri.host
            return if uri.scheme == 'https' || loopback?(uri.host)

            raise ArgumentError, "an MCP URL must use https unless the host is loopback: #{uri}"
          end

          # @param host [String]
          # @return [Boolean]
          def self.loopback?(host)
            host = host.delete_prefix('[').delete_suffix(']')
            host.casecmp?('localhost') || IPAddr.new(host).loopback?
          rescue IPAddr::Error
            false
          end

          # @return [Symbol]
          def kind = :http

          # @yield [Hash] each message that is not the reply we wait for
          # @return [self]
          def open(&on_message)
            @on_message = on_message
            @session_id = nil
            @open = true
            self
          end

          # @param message [Hash]
          # @param timeout [Numeric, nil]
          # @return [Hash] the reply
          def request(message, timeout: nil)
            reply = post(message, timeout: timeout || DEFAULT_TIMEOUT, want: message['id'])
            raise ProtocolError, "MCP server at #{@uri.host} sent no reply to #{message['method']}" unless reply

            reply
          end

          # @param message [Hash]
          # @return [void]
          def notify(message)
            post(message, timeout: DEFAULT_TIMEOUT, want: nil)
            nil
          end

          # @return [Boolean]
          def alive? = @open

          # Ends the session (a DELETE), when there is one.
          #
          # @return [void]
          def close
            was_open = @open
            @open = false
            return unless was_open && @session_id && @egress.allows?(:mcp, @url, nil)

            @connection.request(:delete, @uri, headers, nil, timeout: 5)
          rescue Error
            nil
          end

          private

          def post(message, timeout:, want:, retried: false)
            raise ConnectionError, "MCP session with #{@uri.host} is closed" unless @open

            check_egress!
            status, names, reply = exchange(message, timeout, want)
            keep_session(names)
            return reply if reply
            return post(message, timeout: timeout, want: want, retried: true) if refresh_token?(status, retried)

            check_status!(status, names)
            nil
          end

          # Sends +message+; returns the status, the headers, and the reply
          # to +want+ when one came.
          def exchange(message, timeout, want)
            body = +''
            sse = nil
            reply = nil
            status, names = catch(:replied) do
              @connection.request(:post, @uri, headers, JSON.generate(message), timeout: timeout) do |st, hd, chunk|
                next body << chunk unless st == 200 && event_stream?(hd)

                (sse ||= Sse.new).feed(chunk) do |data|
                  reply = route(data, want)
                  throw :replied, [st, hd] if reply
                end
              end
            end
            reply ||= json_reply(body, want) if (200..299).cover?(status) && !event_stream?(names)
            [status, names, reply]
          end

          def json_reply(body, want)
            return nil if body.strip.empty?

            parsed = JSON.parse(body)
            Array(parsed.is_a?(Array) ? parsed : [parsed]).filter_map { |m| route(m, want) }.first
          rescue JSON::ParserError
            raise ProtocolError, "MCP server at #{@uri.host} sent a body that is not JSON"
          end

          # The reply to +want+, or nil after handing anything else on.
          def route(data, want)
            message = data.is_a?(String) ? parse_event(data) : data
            return nil unless message.is_a?(Hash)
            return message if !want.nil? && message['id'] == want && !message.key?('method')

            answer = @on_message&.call(message)
            post(answer, timeout: DEFAULT_TIMEOUT, want: nil) if answer
            nil
          end

          def parse_event(data)
            JSON.parse(data)
          rescue JSON::ParserError
            nil
          end

          def event_stream?(names) = names.to_h['content-type'].to_s.start_with?('text/event-stream')

          def keep_session(names)
            id = names.to_h['mcp-session-id']
            @session_id = id if id && !id.empty?
          end

          def refresh_token?(status, retried)
            return false unless [401, 403].include?(status) && !retried && @bearer.respond_to?(:call)

            @token = nil
            true
          end

          def check_status!(status, names)
            return if (200..299).cover?(status)

            where = "MCP server at #{@uri.host}"
            case status
            when 401, 403 then raise AuthenticationError, "#{where} refused our credentials (HTTP #{status})"
            when 404 then expired!(where)
            when 300..399 then raise ConnectionError, "#{where} redirected (HTTP #{status}); redirects are not followed"
            when 429, 503
              raise ConnectionError.new("#{where} is unavailable (HTTP #{status})", retry_after: retry_after(names))
            else raise ConnectionError, "#{where} answered HTTP #{status}"
            end
          end

          def expired!(where)
            raise ConnectionError, "#{where} has no MCP endpoint here (HTTP 404)" unless @session_id

            @open = false
            raise ConnectionError, "#{where} ended the MCP session (HTTP 404)"
          end

          def retry_after(names)
            value = names.to_h['retry-after'].to_s
            value.match?(/\A\d+\z/) ? value.to_i : nil
          end

          def check_egress!
            denial = @egress.check(:mcp, @url, nil)
            raise Cosmos::Llm::Egress::DeniedError.new("mcp:#{@uri.host}", denial) if denial
          end

          def headers
            names = { 'Content-Type' => 'application/json', 'Accept' => 'application/json, text/event-stream' }
            names['Mcp-Session-Id'] = @session_id if @session_id
            names['MCP-Protocol-Version'] = protocol_version if protocol_version
            names['Authorization'] = "Bearer #{token}" if @bearer
            @headers.merge(names)
          end

          def token
            return @bearer.to_s unless @bearer.respond_to?(:call)

            @token ||= @bearer.call.to_s
          end
        end

        # Reads Server-Sent Events from chunks: yields each event's +data+
        # (its +data:+ lines joined by newlines). Other fields and comments
        # are skipped.
        #
        # @api private
        class Sse
          def initialize
            @buffer = +''
            @data = []
          end

          # @param chunk [String]
          # @yield [String] each complete event's data
          def feed(chunk)
            @buffer << chunk
            while (newline = @buffer.index("\n"))
              line = @buffer.slice!(0..newline).chomp.delete_suffix("\r")
              if line.empty?
                yield @data.join("\n") unless @data.empty?
                @data = []
              elsif line.start_with?('data:')
                @data << line.delete_prefix('data:').delete_prefix(' ')
              end
            end
          end
        end
      end
    end
  end
end
