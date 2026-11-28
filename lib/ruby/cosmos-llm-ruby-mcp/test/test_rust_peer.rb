# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module MCP
      # The Rust ToolServer (cosmos-llm-backend, -1132) as a real peer, through
      # its mcp_stdio_server example. Skipped unless the example is built:
      #
      #   cd lib/rust/cosmos-llm-backend && cargo build --example mcp_stdio_server --features mcp
      #
      # or COSMOS_MCP_RUST_SERVER names the binary.
      class TestRustPeer < Minitest::Test
        include ServerCleanup

        BUILT = File.expand_path('../../../rust/cosmos-llm-backend/target/debug/examples/mcp_stdio_server', __dir__)

        def setup
          @binary = ENV.fetch('COSMOS_MCP_RUST_SERVER', BUILT)
          skip "the Rust example server is not built (#{@binary})" unless File.executable?(@binary)
        end

        def rust = track(MCP.connect(command: @binary, name: 'rust'))

        def test_the_rust_annotations_map_onto_our_tools
          server = rust
          infos = server.tool_infos.to_h { |info| [info.name, info] }

          assert infos['echo'].read_only? && infos['echo'].idempotent?
          assert infos['paint'].destructive? && infos['paint'].billable
          tools = server.tools.to_h { |t| [t.name, t] }

          refute tools[:echo].approval_required?({})
          assert tools[:paint].approval_required?({})
          assert tools[:paint].billable?
          assert_equal :read_only, tools[:echo].effect
        end

        def test_a_call_round_trips
          outcome = rust.call(:echo, text: 'hi')

          refute outcome.is_error
          assert_includes outcome.text, %(source="mcp:rust/echo">\nhi\n)
          assert_equal '2025-06-18', rust.session.protocol_version
        end
      end
    end
  end
end
