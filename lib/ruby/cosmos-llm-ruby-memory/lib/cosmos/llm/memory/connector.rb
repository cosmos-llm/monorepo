# frozen_string_literal: true

module Cosmos
  module Llm
    module Memory
      # Memory from connected tools, read under a budget (the Rust
      # +connector+ module).
      #
      # A connector is a set of tools a user has hooked up, usually an MCP
      # server (a tracker, a chat workspace, a drive). Reading a little from
      # each tells an assistant what the user works on before they say it.
      # This module decides what to read and reads it, in three pure steps
      # and one that calls out:
      #
      # 1. {ConnectorTool} is a tool as data, lowered from an MCP
      #    +tools/list+ entry ({ConnectorTool.from_mcp}) or an MCP gem
      #    +ToolInfo+. Only tools with MCP's +readOnlyHint: true+ are ever
      #    called; a tool without the hint is skipped, not trusted.
      # 2. {ToolArgSynth.from_schema} fills a tool's arguments from its JSON
      #    Schema and the caller's {ArgHints}, or skips the tool when a
      #    required field (an id, say) cannot be guessed.
      # 3. {Connector.plan} ranks the eligible tools by keywords
      #    ({Connector.score}; -25 for each required id-like field) and lays
      #    out the calls under an {ExploreBudget}: servers, reads per
      #    server, reads per tool, round-robin across servers.
      # 4. {Explore#run} makes the calls through the connectors (an
      #    +MCP::Server+ is used directly), drops meta lines ("found 12
      #    items") and off-domain sources, masks secrets, cuts each source to
      #    +chars_per_source+, stops at +chars_total+, and returns an
      #    {ExploreReport} that says which tools it did not reach and why.
      #
      # {ConnectorMemory} hands the report's sources to an extraction
      # signature, fenced as untrusted content, and proposes (or writes)
      # entries with source +connector+.
      module Connector
      end
    end
  end
end

require_relative 'connector/synth'
require_relative 'connector/explore'
require_relative 'connector/run'
require_relative 'connector/memory'
