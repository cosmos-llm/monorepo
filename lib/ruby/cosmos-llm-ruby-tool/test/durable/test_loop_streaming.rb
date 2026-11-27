# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # Tool::Loop with +stream: true+: each turn streams, chunks reach
      # +on_event+ as +:delta+, and the turn is read from the Message.
      class TestLoopStreaming < Minitest::Test
        Chunk = Cosmos::Llm::StreamChunk

        # Streams one scripted list of chunks per call, and returns the
        # message they add up to, as Provider#stream does.
        class StreamingClient
          attr_reader :requests

          def initialize(turns)
            @turns = turns
            @requests = []
          end

          def completion(_params)
            raise 'the loop should stream'
          end

          def stream(**params)
            @requests << params
            acc = Cosmos::Llm::StreamAccumulator.new
            @turns.fetch(@requests.length - 1).each do |chunk|
              acc.push(chunk)
              yield chunk
            end
            acc.to_message(provider: 'openai')
          end
        end

        def setup
          @echo = Definition.new(:echo) do
            description 'Echoes input'
            parameter :value, type: :string, required: true
            execute { |params| "echoed:#{params[:value]}" }
          end
        end

        def turns
          call = { index: 0, id: 'call_1', name: 'echo', arguments: '{"value":"x"}' }
          usage = { prompt_tokens: 5, completion_tokens: 2 }
          [
            [Chunk.text('Let me '), Chunk.text('echo.'), Chunk.new(tool_calls: [call], finish_reason: 'tool_calls')],
            [Chunk.text('Done.'), Chunk.new(finish_reason: 'stop', usage: usage)]
          ]
        end

        def run_loop(client, events)
          Loop.run(client: client, tools: [@echo], user: 'hi', max_steps: 5, format: :openai, stream: true,
                   on_event: ->(kind, payload) { events << [kind, payload] })
        end

        def test_streams_each_turn_and_runs_the_tools
          events = []
          result = run_loop(StreamingClient.new(turns), events)

          assert_equal 'Done.', result[:text]
          deltas = events.select { |kind, _| kind == :delta }.map { |_, chunk| chunk.text }

          assert_equal ['Let me ', 'echo.', 'Done.'], deltas.reject(&:empty?)
          assert_equal 'echoed:x', events.find { |k, _| k == :tool }[1][:result]
        end

        def test_history_names_the_providers_call_id
          client = StreamingClient.new(turns)
          run_loop(client, [])
          assistant = client.requests.last[:messages].find { |m| m[:role] == 'assistant' }

          assert_equal 'call_1', assistant[:tool_calls].first['id']
          assert_equal 'Let me echo.', assistant[:content]
        end

        def test_usage_comes_from_the_streamed_message
          result = run_loop(StreamingClient.new(turns), [])

          assert_equal 7, result[:usage].total_tokens
        end
      end
    end
  end
end
