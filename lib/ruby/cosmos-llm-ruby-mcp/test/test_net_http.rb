# frozen_string_literal: true

require 'test_helper'
require 'socket'

module Cosmos
  module Llm
    module MCP
      # Transport::NetHttp against a loopback socket: the real HTTP path,
      # no network.
      class TestNetHttp < Minitest::Test
        include ServerCleanup

        # Answers every POST with an MCP reply as an event stream, and keeps
        # the request lines it read.
        class LoopbackEndpoint
          attr_reader :port, :seen

          def initialize
            @server = TCPServer.new('127.0.0.1', 0)
            @port = @server.addr[1]
            @seen = []
            @thread = Thread.new { serve }
          end

          def close
            @thread.kill
            @server.close
          end

          private

          def serve
            loop do
              client = @server.accept
              handle(client)
            ensure
              client&.close
            end
          end

          def handle(client)
            request_line = client.gets
            names = read_headers(client)
            body = client.read(names['content-length'].to_i)
            @seen << request_line.split.first(2)
            return respond(client, 200, '') unless request_line.start_with?('POST')

            message = JSON.parse(body)
            return respond(client, 202, '') unless message['id']

            reply = { 'jsonrpc' => '2.0', 'id' => message['id'], 'result' => result(message['method']) }
            respond(client, 200, "data: #{JSON.generate(reply)}\n\n", 'text/event-stream')
          end

          def read_headers(client)
            names = {}
            while (line = client.gets) && line != "\r\n"
              key, value = line.split(':', 2)
              names[key.downcase] = value.strip
            end
            names
          end

          def result(method)
            case method
            when 'initialize' then { 'protocolVersion' => '2025-06-18', 'capabilities' => {} }
            when 'tools/list'
              { 'tools' => [{ 'name' => 'now', 'annotations' => { 'readOnlyHint' => true } }] }
            else { 'content' => [{ 'type' => 'text', 'text' => 'noon' }] }
            end
          end

          def respond(client, status, body, type = 'application/json')
            client.write("HTTP/1.1 #{status} OK\r\nContent-Type: #{type}\r\nMcp-Session-Id: s9\r\n" \
                         "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
          end
        end

        def setup
          @endpoint = LoopbackEndpoint.new
        rescue SystemCallError => e
          skip "cannot listen on loopback: #{e.message}"
        end

        def teardown
          super
          @endpoint&.close
        end

        def test_a_server_over_loopback_http
          fake = track(Server.new(url: "http://127.0.0.1:#{@endpoint.port}/mcp", trusted: true))

          assert_equal [:now], fake.tools.map(&:name)
          assert_equal 'noon', fake.call(:now).text
          fake.close

          assert_equal %w[POST /mcp], @endpoint.seen.first
          assert_equal %w[DELETE /mcp], @endpoint.seen.last
        end

        def test_an_endpoint_nobody_listens_on_is_a_connection_error
          port = @endpoint.port
          @endpoint.close
          @endpoint = nil

          assert_raises(ConnectionError) { MCP.connect(url: "http://127.0.0.1:#{port}/mcp") }
        end
      end
    end
  end
end
