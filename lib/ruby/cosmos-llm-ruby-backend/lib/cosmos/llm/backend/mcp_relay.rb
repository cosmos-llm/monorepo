# frozen_string_literal: true

require 'socket'

module Cosmos
  module Llm
    module Backend
      # MCP bundles, their lowering, and the tool server's relay. See mcp.rb.
      module Mcp
        # Where the relay finds the tool server ("host:port").
        ADDR_ENV = 'COSMOS_MCP_ADDR'
        # The per-run bearer token the relay presents first.
        TOKEN_ENV = 'COSMOS_MCP_TOKEN'

        # The relay's chunk size.
        RELAY_CHUNK = 16 * 1024

        # The stdio end of the {ToolServer}: what the agent actually spawns
        # as an MCP server. It connects to +addr+, sends the token and a
        # newline, then copies +input+ to the socket and the socket to
        # +output+ until both sides close. The agent closing our stdin ends
        # the session: the server finishes the calls in flight, answers,
        # and closes the socket. Needs nothing but the standard library, so
        # +exe/cosmos-llm-mcp-relay+ loads only this file.
        #
        # @param addr [String] +"127.0.0.1:41000"+
        # @param token [String]
        # @param input [IO]
        # @param output [IO]
        # @return [nil]
        def self.relay_stdio(addr, token, input, output)
          host, _, port = addr.to_s.rpartition(':')
          sock = TCPSocket.new(host, Integer(port, 10))
          sock.write("#{token}\n")
          up = Thread.new do
            pump(input, sock)
          ensure
            begin
              sock.close_write
            rescue IOError, SystemCallError
              nil
            end
          end
          pump(sock, output)
          up.join
          nil
        ensure
          sock&.close
        end

        # {.relay_stdio} with the address and token from {ADDR_ENV} and
        # {TOKEN_ENV}, on this process's stdin and stdout.
        #
        # @raise [ArgumentError] when either is unset
        def self.relay_from_env(env = ENV)
          addr = env[ADDR_ENV] or raise ArgumentError, "#{ADDR_ENV} is not set"
          token = env[TOKEN_ENV] or raise ArgumentError, "#{TOKEN_ENV} is not set"
          $stdout.sync = true
          relay_stdio(addr, token, $stdin, $stdout)
        end

        # @api private
        def self.pump(from, to)
          loop do
            to.write(from.readpartial(RELAY_CHUNK))
            to.flush if to.respond_to?(:flush)
          end
        rescue IOError, SystemCallError
          nil
        end
      end
    end
  end
end
