# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module MCP
      # A Server over stdio, against the fixture server run as a subprocess.
      class TestStdioServer < Minitest::Test
        include ServerCleanup
        include EventCapture

        def server(**) = track(Server.new(**FakeServer.options(**)))

        # The class DSL.
        class Fixture < Server
          command RbConfig.ruby, FakeServer::SCRIPT
          only :echo, :add_note
          prefix 'fx_'
          tool :add_note, as: :note, fixed_arguments: { owner: 'ops' }
          trusted
        end

        # A subclass keeps its parent's settings.
        class NotesOnly < Fixture
          except :echo
        end

        def test_a_server_class
          fixture = track(Fixture.new)

          assert_equal 'fixture', fixture.name
          assert_equal %i[fx_echo note], fixture.tools.map(&:name)
          assert_equal 'ops: hi', fixture.call(:note, text: 'hi').text
          assert_equal [:note], track(NotesOnly.new).tools.map(&:name)
        end

        def test_keywords_override_the_class
          assert_equal 'other', track(Fixture.new(name: 'other', prefix: '')).name
        end

        def tool(server, name) = server.tools.find { |t| t.name.to_s == name }

        def test_connecting_is_lazy
          fake = server

          assert_equal :idle, fake.status
          assert_nil fake.session
        end

        def test_connect_lists_the_tools_as_definitions
          fake = MCP.connect(**FakeServer.options)
          track(fake)

          assert_equal :connected, fake.status
          assert_includes fake.tools.map(&:name), :echo
          assert_equal '2025-06-18', fake.session.protocol_version
          assert_equal 'Be nice.', fake.session.instructions
          assert(fake.tools.all?(Cosmos::Llm::Tool::Definition))
        end

        def test_annotations_set_the_effect_idempotent_and_billable
          fake = server
          echo = tool(fake, 'echo')
          paint = tool(fake, 'paint')

          assert_equal :read_only, echo.effect
          assert echo.idempotent?
          assert paint.billable?
          assert_equal :mutating, paint.effect
          assert_equal({ 'type' => 'object', 'properties' => { 'text' => { 'type' => 'string' } },
                         'required' => ['text'] }, echo.input_schema)
        end

        def test_destructive_tools_require_approval_by_default
          fake = server
          needs = fake.tools.to_h { |t| [t.name.to_s, t.approval_required?({})] }

          assert needs['paint']
          assert needs['untagged'], 'a tool without hints may write'
          refute needs['echo']
          refute needs['add_note'], 'destructiveHint: false'
          assert tool(fake, 'paint').approval_hints.destructive
          refute tool(fake, 'add_note').approval_hints.destructive
        end

        def test_approval_can_be_set_for_the_server_and_per_tool
          always = server(requires_approval: true, tools: { 'paint' => { requires_approval: false } })

          assert tool(always, 'echo').approval_required?({})
          refute tool(always, 'paint').approval_required?({})
          picky = server(requires_approval: ->(info) { info.name == 'echo' })

          assert tool(picky, 'echo').approval_required?({})
          refute tool(picky, 'paint').approval_required?({})
        end

        def test_only_except_and_prefix
          names = server(only: %w[echo paint add_note], except: %w[paint], prefix: 'f_').tools.map(&:name)

          assert_equal %i[f_echo f_add_note], names
        end

        def test_a_rename_with_fixed_arguments
          fake = server(only: %w[add_note], tools: { 'add_note' => { as: 'note', fixed_arguments: { owner: 'ops' } } })
          note = fake.tools.first

          assert_equal :note, note.name
          assert_equal({ 'text' => { 'type' => 'string' } }, note.input_schema['properties'])
          assert_equal ['text'], note.input_schema['required']
          assert_equal 'ops: hello', note.call_outcome({ 'text' => 'hello' }).text.lines[2].chomp
        end

        def test_names_providers_reject_are_rewritten
          assert_includes server.tools.map(&:name), :dotted_name
        end

        def test_a_declared_tool_missing_on_the_server_raises_at_connect
          error = assert_raises(MissingToolError) { MCP.connect(**FakeServer.options(only: %w[echo nope])) }

          assert_equal ['nope'], error.missing
          assert_raises(MissingToolError) { server(tools: { 'gone' => { as: 'x' } }).tools }
        end

        def test_a_call_returns_fenced_text
          outcome = server.call(:echo, text: 'hi')

          assert_includes outcome.text, %(source="mcp:fake/echo">\nhi\n)
          assert outcome.text.start_with?(Untrusted::WARNING)
        end

        def test_a_trusted_server_returns_plain_text
          assert_equal 'hi', server(trusted: true).call('echo', 'text' => 'hi').text
        end

        def test_bad_arguments_never_reach_the_server
          outcome = tool(server, 'echo').call_outcome({})

          assert outcome.is_error
          assert_includes outcome.text, 'Invalid tool arguments'
        end

        def test_an_error_result_and_an_rpc_error_are_error_outcomes
          fake = server(trusted: true)

          assert fake.call(:fail).is_error
          outcome = fake.send(:run, ToolInfo.new(server: 'fake', name: 'missing'), {}, {})

          assert outcome.is_error
          assert_includes outcome.text, 'unknown tool: missing'
        end

        def test_images_come_back_as_blocks
          outcome = server(trusted: true).call(:image)

          assert_equal 'a dot', outcome.text
          assert outcome.multimodal?
        end

        def test_progress_reaches_the_block_and_the_server_sink
          seen = []
          fake = server(trusted: true, on_progress: ->(name, p) { seen << [name, p.progress] })
          direct = []

          assert_equal 'progressed', fake.call(:progress) { |p| direct << p.to_h }.text
          assert_equal [{ 'progress' => 1, 'total' => 2, 'message' => 'step 1' },
                        { 'progress' => 2, 'total' => 2, 'message' => 'step 2' }], direct
          tool(fake, 'progress').call_outcome({})

          assert_equal [['progress', 1], ['progress', 2]], seen
        end

        def test_a_call_that_takes_too_long_is_an_error_and_cancelled
          outcome = server(timeout: 0.3, trusted: true).call(:slow)

          assert outcome.is_error
          assert_includes outcome.text, 'timed out'
        end

        def test_list_changed_relists_on_the_next_tools
          fake = server

          refute_includes fake.tools.map(&:name), :grown
          fake.call(:grow)
          sleep 0.05 until fake.instance_variable_get(:@stale)

          assert_includes fake.tools.map(&:name), :grown
        end

        def test_pages_of_tools_are_joined
          fake = server(env: { 'FAKE_MCP_PAGE' => '3' })

          assert_equal 11, fake.tool_infos.size
        end

        def test_a_protocol_version_we_do_not_speak_is_refused
          assert_raises(ProtocolError) do
            MCP.connect(**FakeServer.options(env: { 'FAKE_MCP_VERSION' => '1999-01-01' }))
          end
        end

        def test_an_older_version_is_accepted
          fake = MCP.connect(**FakeServer.options(env: { 'FAKE_MCP_VERSION' => '2024-11-05' }))
          track(fake)

          assert_equal '2024-11-05', fake.session.protocol_version
        end

        def test_resources_and_prompts
          fake = server

          assert_equal ['file:///readme'], fake.resources.map(&:uri)
          assert_equal ['file:///{path}'], fake.resource_templates.map(&:uri_template)
          assert_equal 'Read me.', fake.read_resource('file:///readme').first.text
          assert_equal ['code'], fake.prompts.first.required_arguments
          prompt = fake.get_prompt(:review, code: 'x = 1')

          assert_equal [:user], prompt.messages.map(&:role)
          assert_equal 'Review: x = 1', prompt.messages.first.text
        end

        def test_a_command_that_cannot_start
          missing = { command: '/nonexistent/mcp-server', name: 'gone' }

          assert_raises(ConnectionError) { MCP.connect(**missing) }
          events = capture_events { assert_empty track(Server.new(**missing)).tools }

          assert_equal [:outage], events.map(&:status)
          assert_equal 'Cosmos::Llm::MCP::ConnectionError', events.first.error
          assert_equal 60_000, events.first.retry_in_ms
        end
      end
    end
  end
end
