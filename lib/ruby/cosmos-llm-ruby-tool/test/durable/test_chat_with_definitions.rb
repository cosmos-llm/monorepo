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

        # A class tool with a multimodal result.
        class Snapshot < Base
          description 'Takes a screenshot'

          def execute(page:) = ["#{page} page", Tool.image_url('https://x/shot.png')]
        end

        def test_a_class_tool_answers_with_its_blocks_and_error_flag
          shot = Message.assistant([Block::ToolUse.new(id: 't1', name: 'snapshot', input: { 'page' => 'home' })])
          bad = Message.assistant([Block::ToolUse.new(id: 't2', name: 'snapshot', input: {})])
          client = FakeClient.new(shot, bad, Message.assistant('seen'))
          chat = Chat.new(client: client, max_steps: 3).with_tools(Snapshot)

          assert_equal 'seen', chat.ask('look').text
          first = chat.messages[2].tool_results.first
          assert_equal [Block::Text, Block::Image], first.content.map(&:class)
          refute first.is_error
          second = chat.messages[4].tool_results.first
          assert second.is_error
          assert_match(/Invalid tool arguments/, second.text)
          assert_equal 'snapshot', client.requests.first[:tools].first.dig('function', 'name')
        end
      end
    end
  end
end
