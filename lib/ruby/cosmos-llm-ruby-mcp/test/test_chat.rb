# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module MCP
      # A Server as a Chat toolset, against the fixture server.
      class TestChat < Minitest::Test
        include ServerCleanup
        include EventCapture

        # Stands in for Cosmos::Llm::Client: records params, replies in turn.
        class FakeClient
          attr_reader :requests

          def initialize(*replies)
            @replies = replies
            @requests = []
          end

          def provider_slug = :openai
          def provider = nil
          def model = 'gpt-4o'

          def reply(params, before_send: nil) # rubocop:disable Lint/UnusedMethodArgument
            @requests << params
            @replies.shift || Message.assistant('done')
          end

          def offered(index) = Array(@requests[index][:tools]).map { |t| t.dig('function', 'name') }
        end

        def call_message(name, input = {}, id: 't1')
          Message.assistant([Block::ToolUse.new(id: id, name: name, input: input)])
        end

        def chat_with(server, *replies)
          client = FakeClient.new(*replies)
          [Chat.new(client: client).with_toolset(:fake, server), client]
        end

        def test_the_tools_are_offered_and_run_in_a_chat
          fake = track(Server.new(**FakeServer.options(only: %w[echo paint], trusted: true)))
          chat, client = chat_with(fake, call_message('echo', { 'text' => 'hi' }), Message.assistant('It said hi.'))

          assert_equal 'It said hi.', chat.ask('Say hi').text
          assert_equal 'hi', chat.messages[2].text
          assert_equal %w[echo paint], client.offered(0)
          assert_empty chat.tools
        end

        def test_a_destructive_tool_waits_for_approval
          fake = track(Server.new(**FakeServer.options(only: %w[paint], trusted: true)))
          chat, = chat_with(fake, call_message('paint', { 'subject' => 'a cat' }), Message.assistant('Painted.'))
          chat.ask('Paint a cat')

          assert_equal :waiting, chat.status
          assert_equal ['paint'], chat.pending_approvals.map(&:tool)
          assert chat.pending_approvals.first.hints.destructive
          chat.approve(chat.pending_approvals.first)

          assert_equal 'Painted.', chat.complete.text
          assert_equal 'painted a cat', chat.messages[2].text
        end

        def test_when_the_server_dies_its_tools_are_dropped_and_the_chat_goes_on
          clock = FakeClock.new
          fake = track(Server.new(**FakeServer.options(only: %w[echo crash], clock: clock, backoff: 30)))
          chat, client = chat_with(fake, call_message('crash'), Message.assistant('It broke.'))
          events = capture_events { chat.ask('Crash it') }

          assert chat.messages[2].tool_result?
          assert_includes chat.messages[2].text, 'MCP server fake is unavailable'
          assert_equal 'It broke.', chat.messages.last.text
          assert_equal %i[connected outage], events.map(&:status)
          assert_equal 30_000, events.last.retry_in_ms

          chat.ask('Still there?')
          assert_empty client.offered(2)
          assert_equal :down, fake.status

          clock.advance(31)
          chat.ask('And now?')
          assert_equal %w[echo crash], client.offered(3)
        end
      end
    end
  end
end
