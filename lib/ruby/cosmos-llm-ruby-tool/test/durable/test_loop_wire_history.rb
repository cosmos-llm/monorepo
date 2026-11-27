# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # One loop run, the same for every provider: two parallel calls, then
      # the same failing call until the loop guard warns, then an answer.
      # The run goes through the real provider and protocol, with only the
      # connection replaced, and each request body sent is checked against
      # that provider's wire rules: tool results answer their calls, turns
      # alternate where the API needs it, and the loop-guard reminder comes
      # after the results.
      class TestLoopWireHistory < Minitest::Test
        # Stands in for the provider's HttpClient: records each body and
        # answers from a queue.
        class Wire
          Request = Struct.new(:headers, :body)
          Response = Struct.new(:status, :body, :headers)

          attr_reader :bodies

          def initialize(replies)
            @replies = replies.dup
            @bodies = []
          end

          def post(_path)
            request = Request.new({}, nil)
            yield request
            @bodies << JSON.parse(JSON.generate(request.body))
            Response.new(200, @replies.shift, {})
          end
        end

        RUN = { 'command' => 'cargo test' }.freeze
        CAT = { 'path' => 'src/lib.rs' }.freeze
        TURNS = 5 # parallel calls, three more failures, the answer

        def tools
          run = Definition.new(:run) do
            description 'Runs a command'
            parameter :command, type: :string, required: true
            execute { |_params| raise 'tests failed' }
          end
          cat = Definition.new(:cat) do
            description 'Reads a file'
            effect :read_only
            parameter :path, type: :string, required: true
            execute { |_params| 'fn main() {}' }
          end
          [run, cat]
        end

        # Runs the loop on +provider+ with +replies+ as the HTTP responses.
        def run_loop(provider, model, replies)
          client = Cosmos::Llm::Client.new(provider, api_key: 'k', model: model)
          wire = Wire.new(replies)
          client.provider.define_singleton_method(:connection_for) { |_model| wire }
          result = Loop.run(client: client, tools: tools, user: 'fix the tests', system: 'Be brief.', max_steps: 10)
          [result, wire.bodies]
        end

        def assert_run(result, bodies)
          assert_equal :finished, result[:reason]
          assert_equal 'Fixed.', result[:text]
          assert_equal TURNS, bodies.size
          assert_equal [:repeated_failure], result[:loop_detections].map(&:trigger)
          assert_operator result[:usage].total_tokens, :>, 0
        end

        def reminder?(text) = text.to_s.start_with?('<system-reminder>')

        # --- OpenAI chat completions --------------------------------------

        def openai_reply(calls, text: nil)
          message = { 'role' => 'assistant', 'content' => text }
          unless calls.empty?
            message['tool_calls'] = calls.map do |id, name, args|
              { 'id' => id, 'type' => 'function', 'function' => { 'name' => name, 'arguments' => JSON.generate(args) } }
            end
          end
          { 'id' => 'r', 'object' => 'chat.completion', 'model' => 'gpt-4o',
            'choices' => [{ 'index' => 0, 'message' => message,
                            'finish_reason' => calls.empty? ? 'stop' : 'tool_calls' }],
            'usage' => { 'prompt_tokens' => 10, 'completion_tokens' => 2, 'total_tokens' => 12 } }
        end

        # Every assistant tool call is answered by a +tool+ message before
        # anything else, and nothing answers a call that was not made.
        def assert_valid_openai(messages)
          assert_equal(%w[system user], messages.first(2).map { |m| m['role'] })
          open = []
          messages.each do |m|
            if m['role'] == 'tool'
              assert_includes open, m['tool_call_id']
              open.delete(m['tool_call_id'])
            else
              assert_empty open, "unanswered calls before a #{m['role']} message"
              open = Array(m['tool_calls']).map { |c| c['id'] }
            end
          end
          assert_empty open
        end

        def test_openai
          replies = [openai_reply([['call_a', 'run', RUN], ['call_b', 'cat', CAT]])]
          replies.concat((1..3).map { |i| openai_reply([["call_#{i}", 'run', RUN]]) })
          replies << openai_reply([], text: 'Fixed.')
          result, bodies = run_loop(:openai, 'gpt-4o', replies)

          assert_run(result, bodies)
          bodies.each { |body| assert_valid_openai(body['messages']) }
          refute bodies.last.key?('system')
          assert_equal(%w[function function], bodies.first['tools'].map { |t| t['type'] })

          messages = bodies.last['messages']
          assistant = messages[2]
          assert_nil assistant['content']
          assert_equal(%w[run cat], assistant['tool_calls'].map { |c| c.dig('function', 'name') })
          assert_equal({ 'command' => 'cargo test' },
                       JSON.parse(assistant['tool_calls'][0].dig('function', 'arguments')))
          assert_equal(%w[tool tool], messages[3, 2].map { |m| m['role'] })
          assert_equal(["Tool error: Error executing tool 'run': tests failed", 'fn main() {}'],
                       messages[3, 2].map { |m| m['content'] })

          # The reminder is a user message right after the fourth failure's result.
          at = messages.index { |m| m['role'] == 'user' && reminder?(m['content']) }
          assert_equal 'tool', messages[at - 1]['role']
          assert_equal at, messages.size - 1
          assert_equal(1, messages.count { |m| reminder?(m['content']) })
        end

        # --- Anthropic messages -------------------------------------------

        def anthropic_reply(calls, text: nil)
          content = []
          content << { 'type' => 'text', 'text' => text } if text
          calls.each do |id, name, args|
            content << { 'type' => 'tool_use', 'id' => id, 'name' => name, 'input' => args }
          end
          { 'id' => 'msg', 'type' => 'message', 'role' => 'assistant', 'model' => 'claude-sonnet-4-6',
            'content' => content, 'stop_reason' => calls.empty? ? 'end_turn' : 'tool_use',
            'usage' => { 'input_tokens' => 10, 'output_tokens' => 2 } }
        end

        # Turns alternate, starting with the user. Each assistant turn's
        # +tool_use+ blocks are answered, first thing, by +tool_result+
        # blocks in the next user turn.
        def assert_valid_anthropic(messages)
          assert_equal((%w[user assistant] * (messages.size / 2)) + (messages.size.odd? ? ['user'] : []),
                       messages.map { |m| m['role'] })
          messages.each_cons(2) do |turn, following|
            next unless turn['role'] == 'assistant' && turn['content'].is_a?(Array)

            ids = turn['content'].select { |b| b['type'] == 'tool_use' }.map { |b| b['id'] }
            next if ids.empty?

            results = following['content'].take(ids.size)
            assert(results.all? { |b| b['type'] == 'tool_result' }, 'tool results come first')
            assert_equal(ids, results.map { |b| b['tool_use_id'] })
          end
        end

        def test_anthropic
          replies = [anthropic_reply([['toolu_a', 'run', RUN], ['toolu_b', 'cat', CAT]], text: 'Looking.')]
          replies.concat((1..3).map { |i| anthropic_reply([["toolu_#{i}", 'run', RUN]]) })
          replies << anthropic_reply([], text: 'Fixed.')
          result, bodies = run_loop(:anthropic, 'claude-sonnet-4-6', replies)

          assert_run(result, bodies)
          bodies.each { |body| assert_valid_anthropic(body['messages']) }
          assert_equal 'Be brief.', bodies.last['system']
          assert_equal(%w[run cat], bodies.first['tools'].map { |t| t['name'] })
          assert bodies.first['tools'].first.key?('input_schema')

          messages = bodies.last['messages']
          assert_equal 'fix the tests', messages[0]['content']
          assert_equal(%w[text tool_use tool_use], messages[1]['content'].map { |b| b['type'] })
          first_results = messages[2]['content']
          assert_equal([true, false], first_results.map { |b| b['is_error'] || false })

          # The reminder is a text block inside the fourth failure's result turn, after the result.
          last = messages.last
          assert_equal 'user', last['role']
          assert_equal(%w[tool_result text], last['content'].map { |b| b['type'] })
          assert reminder?(last['content'].last['text'])
          assert_includes last['content'].last['text'], 'cargo test'
        end

        # --- Gemini -------------------------------------------------------

        def gemini_reply(calls, text: nil)
          parts = []
          parts << { 'text' => text } if text
          calls.each { |name, args| parts << { 'functionCall' => { 'name' => name, 'args' => args } } }
          { 'candidates' => [{ 'content' => { 'role' => 'model', 'parts' => parts }, 'finishReason' => 'STOP' }],
            'usageMetadata' => { 'promptTokenCount' => 10, 'candidatesTokenCount' => 2, 'totalTokenCount' => 12 },
            'modelVersion' => 'gemini-2.0-flash' }
        end

        # Turns alternate user / model. Each model turn's function calls are
        # answered, first thing, by function responses with the same names
        # in the next user turn.
        def assert_valid_gemini(contents)
          contents.each_with_index do |c, i|
            assert_equal(i.even? ? 'user' : 'model', c['role'])
          end
          contents.each_cons(2) do |turn, following|
            names = turn['parts'].filter_map { |p| p.dig('functionCall', 'name') }
            next if names.empty?

            responses = following['parts'].take(names.size)
            assert_equal(names, responses.map { |p| p.dig('functionResponse', 'name') })
          end
        end

        def test_gemini
          replies = [gemini_reply([['run', RUN], ['cat', CAT]])]
          replies.concat(Array.new(3) { gemini_reply([['run', RUN]]) })
          replies << gemini_reply([], text: 'Fixed.')
          result, bodies = run_loop(:google, 'gemini-2.0-flash', replies)

          assert_run(result, bodies)
          bodies.each { |body| assert_valid_gemini(body['contents']) }
          assert_equal({ 'parts' => [{ 'text' => 'Be brief.' }] }, bodies.last['systemInstruction'])
          declared = bodies.first['tools'].first['functionDeclarations'].map { |f| f['name'] }
          assert_equal %w[run cat], declared

          contents = bodies.last['contents']
          assert_equal({ 'name' => 'cat', 'response' => { 'result' => 'fn main() {}' } },
                       contents[2]['parts'][1]['functionResponse'])

          # The reminder is a text part in the fourth failure's response turn, after the response.
          last = contents.last
          assert_equal 'user', last['role']
          assert_equal 'run', last['parts'][0].dig('functionResponse', 'name')
          assert reminder?(last['parts'][1]['text'])
          assert_equal 2, last['parts'].size
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
