# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module MCP
      # The Streamable HTTP transport, against an in-process fake endpoint
      # (no sockets).
      class TestHttp < Minitest::Test
        include ServerCleanup
        include EventCapture

        TOOLS = [{ 'name' => 'search', 'inputSchema' => { 'type' => 'object' },
                   'annotations' => { 'readOnlyHint' => true } }].freeze

        # Stands in for Transport::NetHttp: answers like an MCP server,
        # as JSON or as an event stream, and records every request.
        class FakeHttp
          attr_reader :requests
          attr_accessor :mode, :statuses

          def initialize(mode: :json)
            @mode = mode
            @requests = []
            @statuses = []
          end

          def request(verb, uri, headers, body = nil, timeout: nil, &) # rubocop:disable Lint/UnusedMethodArgument
            message = body && JSON.parse(body)
            @requests << { verb: verb, uri: uri.to_s, headers: headers, message: message }
            scripted = @statuses.shift
            return scripted if scripted
            return [200, {}] if verb == :delete
            return [202, {}] unless message['id']

            respond(message, &)
          end

          def sent(method) = @requests.select { |r| r[:message] && r[:message]['method'] == method }

          private

          def respond(message)
            reply = { 'jsonrpc' => '2.0', 'id' => message['id'], 'result' => result(message) }
            names = { 'mcp-session-id' => 'sess-1' }
            if @mode == :sse
              names['content-type'] = 'text/event-stream'
              progress = { 'jsonrpc' => '2.0', 'method' => 'notifications/progress',
                           'params' => { 'progressToken' => message.dig('params', '_meta', 'progressToken'),
                                         'progress' => 1 } }
              yield 200, names, "event: message\r\ndata: #{JSON.generate(progress)}\r\n\r\n: comment\n"
              yield 200, names, "data: #{JSON.generate(reply)}\n\n"
            else
              yield 200, names.merge('content-type' => 'application/json'), JSON.generate(reply)
            end
            [200, names]
          end

          def result(message)
            case message['method']
            when 'initialize' then { 'protocolVersion' => '2025-03-26', 'capabilities' => { 'tools' => {} } }
            when 'tools/list' then { 'tools' => TOOLS }
            when 'tools/call' then { 'content' => [{ 'type' => 'text', 'text' => 'found it' }] }
            else {}
            end
          end
        end

        def http_server(connection, **)
          track(Server.new(url: 'https://mcp.example.com/mcp', connection: connection, name: 'remote', **))
        end

        def test_json_replies
          http = FakeHttp.new
          fake = http_server(http, trusted: true)

          assert_equal [:search], fake.tools.map(&:name)
          assert_equal 'found it', fake.call(:search).text
          assert_equal '2025-03-26', fake.session.protocol_version
        end

        def test_the_session_id_and_version_are_sent_back
          http = FakeHttp.new
          http_server(http).tools

          first, *rest = http.requests

          assert_nil first[:headers]['Mcp-Session-Id']
          assert_equal 'application/json, text/event-stream', first[:headers]['Accept']
          assert(rest.all? { |r| r[:headers]['Mcp-Session-Id'] == 'sess-1' })
          assert_equal '2025-03-26', http.sent('tools/list').first[:headers]['MCP-Protocol-Version']
          assert_equal 1, http.sent('notifications/initialized').size
        end

        def test_event_stream_replies_carry_progress_first
          seen = []
          fake = http_server(FakeHttp.new(mode: :sse), trusted: true)

          assert_equal 'found it', fake.call(:search) { |p| seen << p.progress }.text
          assert_equal [1], seen
        end

        def test_close_ends_the_session
          http = FakeHttp.new
          fake = http_server(http)
          fake.tools
          fake.close

          assert_equal :delete, http.requests.last[:verb]
          assert_equal 'sess-1', http.requests.last[:headers]['Mcp-Session-Id']
        end

        def test_a_bearer_callable_is_asked_again_after_an_unauthorized
          tokens = %w[old new]
          http = FakeHttp.new
          http.statuses = [[401, {}]]
          fake = http_server(http, bearer: -> { tokens.shift })

          assert_equal [:search], fake.tools.map(&:name)
          assert_equal(['Bearer old', 'Bearer new'], http.requests.first(2).map { |r| r[:headers]['Authorization'] })
        end

        def test_a_refused_static_token_is_an_outage
          http = FakeHttp.new
          http.statuses = [[401, {}]]
          events = capture_events { assert_empty http_server(http, bearer: 'tok').tools }

          assert_equal 'Cosmos::Llm::MCP::AuthenticationError', events.last.error
        end

        def test_retry_after_sets_the_backoff
          clock = FakeClock.new
          http = FakeHttp.new
          http.statuses = [[503, { 'retry-after' => '5' }]]
          fake = http_server(http, clock: clock)
          events = capture_events { assert_empty fake.tools }

          assert_equal 5000, events.last.retry_in_ms
          assert_empty fake.tools
          assert_equal 1, http.requests.size
          clock.advance(6)

          assert_equal [:search], fake.tools.map(&:name)
        end

        def test_redirects_are_not_followed
          http = FakeHttp.new
          http.statuses = [[307, { 'location' => 'https://elsewhere/' }]]

          error = assert_raises(ConnectionError) { http_server(http).connect! }
          assert_includes error.message, 'redirects are not followed'
        end

        def test_an_expired_session_reconnects_after_the_backoff
          clock = FakeClock.new
          http = FakeHttp.new
          fake = http_server(http, clock: clock, trusted: true)
          fake.tools
          http.statuses = [[404, {}]]

          assert_includes fake.call(:search).text, 'unavailable'
          clock.advance(61)

          assert_equal 'found it', fake.call(:search).text
          assert_equal 2, http.sent('initialize').size
        end

        def test_http_needs_https_except_on_loopback
          assert_raises(ArgumentError) { Transport::Http.new(url: 'http://mcp.example.com/mcp') }
          Transport::Http.new(url: 'http://127.0.0.1:8080/mcp')
          Transport::Http.new(url: 'http://localhost/mcp')
          Transport::Http.new(url: 'http://[::1]:9000/mcp')
        end

        def test_the_egress_policy_is_checked_before_anything_is_sent
          http = FakeHttp.new
          policy = Cosmos::Llm::Egress::Policy.allowlist.allow_base_url('https://other.example.com/mcp')

          assert_raises(Cosmos::Llm::Egress::DeniedError) do
            http_server(http, egress_policy: policy).connect!
          end
          assert_empty http.requests
        end

        def test_an_allowlisted_endpoint_is_reached
          policy = Cosmos::Llm::Egress::Policy.allowlist.allow_base_url('https://MCP.example.com/mcp/')

          assert_equal [:search], http_server(FakeHttp.new, egress_policy: policy).tools.map(&:name)
        end

        def test_the_mcp_route_can_be_denied
          policy = Cosmos::Llm::Egress::Policy.allowlist.allow_base_url('https://mcp.example.com/mcp').deny_route(:mcp)

          assert_raises(Cosmos::Llm::Egress::DeniedError) { http_server(FakeHttp.new, egress_policy: policy).connect! }
        end
      end
    end
  end
end
