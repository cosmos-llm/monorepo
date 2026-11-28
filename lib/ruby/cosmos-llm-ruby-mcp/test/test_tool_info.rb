# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module MCP
      # tools/list entries lowered into ToolInfo, read as the Rust
      # ConnectorTool::from_mcp reads them and as the Rust ToolServer writes
      # them.
      class TestToolInfo < Minitest::Test
        # What the Rust ToolServer::mcp_tool writes for a read-only,
        # idempotent tool and for a billable one (its own test asserts these
        # annotations).
        RUST_ECHO = {
          'name' => 'echo', 'description' => 'Echoes',
          'inputSchema' => { 'type' => 'object', 'properties' => { 'text' => { 'type' => 'string' } },
                             'required' => ['text'] },
          'annotations' => { 'readOnlyHint' => true, 'destructiveHint' => false, 'idempotentHint' => true }
        }.freeze
        RUST_PAINT = {
          'name' => 'paint', 'description' => 'Paints', 'inputSchema' => { 'type' => 'object' },
          'annotations' => { 'readOnlyHint' => false, 'destructiveHint' => false, 'idempotentHint' => false },
          '_meta' => { 'cosmos/billable' => true }
        }.freeze

        def test_reads_the_rust_tool_server_annotations
          echo = ToolInfo.from_mcp('host', RUST_ECHO)

          assert_equal %w[host echo], [echo.server, echo.name]
          assert echo.read_only?
          assert echo.idempotent?
          refute echo.destructive?
          refute echo.billable
          assert_equal :read_only, echo.effect
          assert_equal ['text'], echo.input_schema['required']
        end

        def test_reads_billable_from_meta
          paint = ToolInfo.from_mcp('host', RUST_PAINT)

          assert paint.billable
          refute paint.destructive?
          assert_equal :mutating, paint.effect
        end

        def test_a_tool_without_hints_counts_as_destructive
          info = ToolInfo.from_mcp('s', { 'name' => 'x' })

          assert_nil info.read_only
          assert info.destructive?
          assert_equal :unknown, info.effect
          assert_equal({ 'type' => 'object' }, info.input_schema)
        end

        def test_entries_without_a_name_are_skipped
          list = { 'tools' => [{ 'name' => '' }, { 'description' => 'no name' }, 'junk', RUST_ECHO] }

          assert_equal ['echo'], ToolInfo.from_mcp_list('s', list).map(&:name)
          assert_equal ['echo'], ToolInfo.from_mcp_list('s', [RUST_ECHO]).map(&:name)
        end

        def test_round_trips_through_json
          [RUST_ECHO, RUST_PAINT, { 'name' => 'bare' }].each do |entry|
            info = ToolInfo.from_mcp('s', entry)

            assert_equal info, ToolInfo.from_h(JSON.parse(JSON.generate(info.to_h)))
          end
        end

        def test_to_h_leaves_out_hints_not_given
          expected = { 'server' => 's', 'name' => 'bare', 'description' => '',
                       'input_schema' => { 'type' => 'object' } }

          assert_equal expected, ToolInfo.from_mcp('s', { 'name' => 'bare' }).to_h
        end
      end
    end
  end
end
