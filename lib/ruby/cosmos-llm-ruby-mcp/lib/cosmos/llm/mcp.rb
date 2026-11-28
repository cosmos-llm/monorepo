# frozen_string_literal: true

require 'cosmos/llm'
require 'cosmos/llm/tool'
require 'cosmos/llm/mcp/version'
require 'cosmos/llm/mcp/errors'
require 'cosmos/llm/mcp/untrusted'
require 'cosmos/llm/mcp/tool_info'
require 'cosmos/llm/mcp/call_result'
require 'cosmos/llm/mcp/primitives'
require 'cosmos/llm/mcp/transport/stdio'
require 'cosmos/llm/mcp/transport/net_http'
require 'cosmos/llm/mcp/transport/http'
require 'cosmos/llm/mcp/session'
require 'cosmos/llm/mcp/server'

module Cosmos
  module Llm
    # A Model Context Protocol client: a server's tools as
    # +Cosmos::Llm::Tool::Definition+s, for a +Chat+ or a +Tool::Loop+.
    #
    # It speaks MCP 2025-06-18 (and accepts 2025-03-26 and 2024-11-05) over
    # stdio (newline-delimited JSON-RPC to a subprocess) or Streamable HTTP.
    # The protocol layer is our own rather than the official +mcp+ gem: the
    # client half of MCP that tools need is small, and owning it keeps the
    # mapping onto our tool IRs, egress policy and untrusted-content fencing
    # in one place, with no runtime dependency.
    #
    # @example Connect and chat
    #   require 'cosmos/llm/mcp'
    #
    #   files = Cosmos::Llm::MCP.connect(command: %w[npx -y @modelcontextprotocol/server-filesystem /srv/docs])
    #   chat = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6')
    #   chat.with_toolset(:files, files).ask('Which docs mention retention?')
    #
    # @see Cosmos::Llm::MCP::Server
    module MCP
      # Builds a {Server} and connects to it now, raising if it cannot.
      #
      # @param options [Hash] as for {Server#initialize}: +command:+ or
      #   +url:+ (or +transport:+), plus +only:+, +except:+, +prefix:+,
      #   +tools:+, +requires_approval:+, +trusted:+, +name:+, ...
      # @return [Server]
      # @raise [ConnectionError, ProtocolError, MissingToolError]
      # @example
      #   MCP.connect(url: 'https://mcp.example.com/mcp', bearer: ENV.fetch('MCP_TOKEN'), only: %w[search])
      def self.connect(**) = Server.new(**).connect!
    end
  end
end
