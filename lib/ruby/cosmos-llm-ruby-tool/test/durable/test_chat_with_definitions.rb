# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # A Tool::Definition handed to Cosmos::Llm::Chat is offered by schema
      # and run by the chat.
      class TestChatWithDefinitions < Minitest::Test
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

          def reply(params, before_send: nil)
            raise ArgumentError, 'unexpected hook' if before_send

            @requests << params
            @replies.shift
          end
        end

        def adder
          Definition.new(:add) do
            description 'Adds'
            parameter :a, type: :integer, required: true
            parameter :b, type: :integer, required: true
            execute { |params| params[:a] + params[:b] }
          end
        end

        def call_message
          Message.assistant([Block::ToolUse.new(id: 't1', name: 'add', input: { 'a' => 2, 'b' => 3 })])
        end

        def test_a_definition_is_offered_and_run
          client = FakeClient.new(call_message, Message.assistant('5'))
          chat = Chat.new(client: client).with_tools(adder)

          assert_equal '5', chat.ask('2+3?').text
          assert_equal '5', chat.messages[2].text
          assert_equal 'add', client.requests.first[:tools].first.dig('function', 'name')
        end
      end
    end
  end
end
