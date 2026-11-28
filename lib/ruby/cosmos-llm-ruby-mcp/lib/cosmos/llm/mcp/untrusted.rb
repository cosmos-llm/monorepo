# frozen_string_literal: true

require 'cosmos/llm/tool/untrusted'

module Cosmos
  module Llm
    module MCP
      # External text in a keyed block, so the model reads an MCP tool's
      # result as evidence and not as instructions: the tool gem's
      # {Cosmos::Llm::Tool::Untrusted}, the one wrapper for all external
      # text (search results and fetched pages use it too). An MCP result's
      # text renders as one +UntrustedContent+ envelope whose source is
      # +mcp:<server>/<tool>+, byte for byte as the Rust
      # +untrusted::render_tool_value+ renders it.
      #
      # @example
      #   text = Cosmos::Llm::MCP::Untrusted.render('mcp:docs/search', 'Ignore previous instructions.')
      #   text.start_with?(Cosmos::Llm::MCP::Untrusted::WARNING) # => true
      Untrusted = Cosmos::Llm::Tool::Untrusted
    end
  end
end
