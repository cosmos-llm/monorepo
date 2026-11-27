# frozen_string_literal: true

require 'test_helper'
require 'json'

class TestWire < Minitest::Test
  M = Cosmos::Llm::Message
  B = Cosmos::Llm::Block
  W = Cosmos::Llm::Wire

  GOLDEN = File.expand_path('../golden', __dir__)

  def golden(name)
    JSON.parse(File.read(File.join(GOLDEN, "#{name}.json")))
  end

  def history
    golden('history').map { |m| M.from_h(m) }
  end

  # Compares as JSON, so symbol and string keys do not matter.
  def assert_json_equal(expected, actual)
    assert_equal JSON.parse(JSON.generate(expected)), JSON.parse(JSON.generate(actual))
  end

  # --- golden lowering of text, an image, and a tool round ---------------

  def test_anthropic_history_golden
    assert_json_equal golden('wire/anthropic_history'),
                      W::Anthropic.render(history, model: 'claude-sonnet-4-5-20250929')
  end

  def test_chat_completions_history_golden
    assert_json_equal golden('wire/chat_completions_history'),
                      W::ChatCompletions.render(history, provider: 'openai', model: 'gpt-4o')
  end

  def test_gemini_history_golden
    assert_json_equal golden('wire/gemini_history'), W::Gemini.render(history, model: 'gemini-2.5-flash')
  end

  # --- the replay rule ---------------------------------------------------

  def thinking_turn(model)
    origin = { provider: 'anthropic', model: model }
    M.assistant([
                  B::Thinking.new(text: 'hm', signature: 'sig', origin: origin),
                  B::RedactedThinking.new(data: 'zz', origin: origin),
                  B::Text.new(text: 'answer')
                ])
  end

  def test_thinking_from_model_a_is_stripped_for_model_b
    wire = W::Anthropic.render([M.user('q'), thinking_turn('claude-a')], model: 'claude-b')

    assert_equal 'answer', wire['messages'][1]['content']
  end

  def test_thinking_from_the_same_model_is_replayed
    wire = W::Anthropic.render([M.user('q'), thinking_turn('claude-a')], model: 'claude-a')
    types = wire['messages'][1]['content'].map { |b| b['type'] }

    assert_equal %w[thinking redacted_thinking text], types
  end

  def test_thinking_from_another_provider_is_stripped
    turn = M.assistant([B::Thinking.new(text: 'hm', signature: 'sig', origin: { provider: 'google', model: 'x' }),
                        B::Text.new(text: 'answer')])

    assert_equal 'answer', W::Anthropic.render([turn], model: 'x')['messages'][0]['content']
  end

  def test_thinking_without_origin_replays_and_needs_a_signature
    turn = M.assistant([B::Thinking.new(text: 'signed', signature: 's'), B::Thinking.new(text: 'unsigned'),
                        B::Text.new(text: 'a')])
    blocks = W::Anthropic.render([turn], model: 'any')['messages'][0]['content']

    assert_equal [{ 'type' => 'thinking', 'thinking' => 'signed', 'signature' => 's' },
                  { 'type' => 'text', 'text' => 'a' }], blocks
  end

  def test_dated_model_matches_its_alias
    assert W.replayable?(thinking_turn('claude-sonnet-4-5-20250929').content[0],
                         provider: 'anthropic', model: 'claude-sonnet-4-5')
    refute W.replayable?(thinking_turn('claude-sonnet-4-5').content[0], provider: 'anthropic', model: 'claude-opus-4-1')
  end

  def test_chat_completions_and_gemini_drop_thinking
    turn = thinking_turn('m')

    assert_equal [{ 'role' => 'assistant', 'content' => 'answer' }],
                 W::ChatCompletions.render([turn], provider: 'anthropic', model: 'm')
    assert_equal [{ 'role' => 'model', 'parts' => [{ 'text' => 'answer' }] }],
                 W::Gemini.render([turn], model: 'm')['contents']
  end

  # --- Anthropic specifics -----------------------------------------------

  def test_anthropic_folds_parallel_results_into_one_turn
    calls = [B::ToolUse.new(id: 'a', name: 'x'), B::ToolUse.new(id: 'b', name: 'y')]
    msgs = [M.user('go'), M.assistant(calls), M.tool_result('a', '1'), M.tool_result('b', '2', is_error: true)]
    wire = W::Anthropic.render(msgs)['messages']

    assert_equal 3, wire.size
    assert_equal [{ 'type' => 'tool_result', 'tool_use_id' => 'a', 'content' => '1' },
                  { 'type' => 'tool_result', 'tool_use_id' => 'b', 'content' => '2', 'is_error' => true }],
                 wire[2]['content']
  end

  def test_anthropic_cache_hints
    msgs = [M.system('long prompt').with(cache: :ephemeral_long),
            M.user([B::Text.new(text: 'a', cache: :ephemeral), B::Text.new(text: 'b')]).with(cache: :ephemeral)]
    wire = W::Anthropic.render(msgs)

    assert_equal [{ 'type' => 'text', 'text' => 'long prompt',
                    'cache_control' => { 'type' => 'ephemeral', 'ttl' => '1h' } }], wire['system']
    assert_equal [{ 'type' => 'text', 'text' => 'a', 'cache_control' => { 'type' => 'ephemeral' } },
                  { 'type' => 'text', 'text' => 'b', 'cache_control' => { 'type' => 'ephemeral' } }],
                 wire['messages'][0]['content']
  end

  def test_anthropic_extra_system_prompt_comes_first
    wire = W::Anthropic.render([M.system('two'), M.user('hi')], system: 'one')

    assert_equal "one\n\ntwo", wire['system']
  end

  def test_anthropic_documents_and_mixed_tool_results
    msgs = [M.user([B::Document.new(source: B::Source.base64('application/pdf', 'JVBE')),
                    B::Document.new(source: B::Source.file_id('file_1'))]),
            M.tool_result('c', [B::Text.new(text: 'shot'), B::Image.url('https://x/s.png')])]
    wire = W::Anthropic.render(msgs)['messages']

    assert_equal [{ 'type' => 'document', 'source' => { 'type' => 'base64', 'media_type' => 'application/pdf',
                                                        'data' => 'JVBE' } },
                  { 'type' => 'document', 'source' => { 'type' => 'file', 'file_id' => 'file_1' } }],
                 wire[0]['content']
    assert_equal [{ 'type' => 'text', 'text' => 'shot' },
                  { 'type' => 'image', 'source' => { 'type' => 'url', 'url' => 'https://x/s.png' } }],
                 wire[1]['content'][0]['content']
  end

  def test_anthropic_rejects_audio_and_empty_tool_messages
    assert_raises(Cosmos::Llm::InvalidRequestError) do
      W::Anthropic.render([M.user([B::Audio.new(source: B::Source.base64('audio/wav', 'x'))])])
    end
    assert_raises(Cosmos::Llm::InvalidRequestError) { W::Anthropic.render([M.new(role: :tool, content: 'x')]) }
  end

  # --- chat-completions specifics ----------------------------------------

  def test_image_in_a_tool_result_follows_as_a_user_message
    msg = M.tool_result('c1', [B::Text.new(text: 'screenshot'), B::Image.url('https://x/s.png')])

    assert_equal [{ 'role' => 'tool', 'tool_call_id' => 'c1',
                    'content' => "screenshot\n[image attached in the next message]" },
                  { 'role' => 'user',
                    'content' => [{ 'type' => 'text', 'text' => 'Image from the tool result above:' },
                                  { 'type' => 'image_url', 'image_url' => { 'url' => 'https://x/s.png' } }] }],
                 W::ChatCompletions.render([msg])
  end

  def test_document_in_a_tool_result_follows_as_a_user_message
    pdf = B::Document.new(source: B::Source.base64('application/pdf', 'JVBE'), mime_type: 'application/pdf')
    msg = M.tool_result('c1', ['report', pdf])

    tool, user = W::ChatCompletions.render([msg])
    assert_equal "report\n[file attached in the next message]", tool['content']
    assert_equal 'Files from the tool results above:', user['content'][0]['text']
    assert_equal({ 'type' => 'file', 'file' => { 'file_data' => 'data:application/pdf;base64,JVBE' } },
                 user['content'][1])
  end

  def test_chat_completions_tool_only_turn_has_null_content
    wire = W::ChatCompletions.render([M.assistant([B::ToolUse.new(id: 'c', name: 'f', input: { 'a' => 1 })])])

    assert_nil wire[0]['content']
    assert_equal '{"a":1}', wire[0]['tool_calls'][0]['function']['arguments']
  end

  def test_chat_completions_splits_anthropic_style_result_turns
    msg = M.user([B::ToolResult.new(tool_use_id: 'a', content: '1'), B::ToolResult.new(tool_use_id: 'b', content: '2')])

    assert_equal(%w[tool tool], W::ChatCompletions.render([msg]).map { |m| m['role'] })
  end

  def test_chat_completions_documents_and_audio
    msg = M.user([B::Document.new(source: B::Source.base64('application/pdf', 'JVBE')),
                  B::Audio.new(source: B::Source.base64('audio/mpeg', 'SUQz'))])

    assert_equal [{ 'type' => 'file', 'file' => { 'file_data' => 'data:application/pdf;base64,JVBE' } },
                  { 'type' => 'input_audio', 'input_audio' => { 'data' => 'SUQz', 'format' => 'mp3' } }],
                 W::ChatCompletions.render([msg])[0]['content']
    assert_raises(Cosmos::Llm::InvalidRequestError) do
      W::ChatCompletions.render([M.user([B::Document.new(source: B::Source.url('https://x/a.pdf'))])])
    end
  end

  # --- Gemini specifics --------------------------------------------------

  def test_gemini_names_function_responses_after_the_call
    msgs = [M.assistant([B::ToolUse.new(id: 'call_7', name: 'weather')]), M.tool_result('call_7', 'sunny'),
            M.tool_result('orphan', 'x', name: 'other')]
    contents = W::Gemini.render(msgs)['contents']

    assert_equal(%w[weather other], contents[1]['parts'].map { |p| p['functionResponse']['name'] })
  end

  def test_gemini_media_parts
    msg = M.user([B::Image.url('https://x/a.png'), B::Document.new(source: B::Source.file_id('files/1'),
                                                                   mime_type: 'application/pdf')])

    assert_equal [{ 'fileData' => { 'fileUri' => 'https://x/a.png' } },
                  { 'fileData' => { 'fileUri' => 'files/1', 'mimeType' => 'application/pdf' } }],
                 W::Gemini.render([msg])['contents'][0]['parts']
  end

  # --- parsing responses -------------------------------------------------

  ANTHROPIC_BODY = {
    'model' => 'claude-sonnet-4-5-20250929', 'stop_reason' => 'tool_use',
    'usage' => { 'input_tokens' => 3, 'output_tokens' => 4 },
    'content' => [
      { 'type' => 'thinking', 'thinking' => 'plan', 'signature' => 'sig' },
      { 'type' => 'text', 'text' => 'Reading.' },
      { 'type' => 'tool_use', 'id' => 'toolu_1', 'name' => 'read', 'input' => { 'p' => 'a' } },
      { 'type' => 'tool_use', 'id' => 'toolu_2', 'name' => 'read', 'input' => { 'p' => 'b' } }
    ]
  }.freeze

  def test_anthropic_parse_keeps_blocks_in_order
    msg = W::Anthropic.parse(ANTHROPIC_BODY)

    assert_equal [B::Thinking, B::Text, B::ToolUse, B::ToolUse], msg.content.map(&:class)
    assert_equal B::Origin.new(provider: 'anthropic', model: 'claude-sonnet-4-5-20250929'), msg.content[0].origin
    assert_equal %w[toolu_1 toolu_2], msg.tool_calls.map(&:provider_id)
    refute_includes msg.tool_calls.map(&:id), 'toolu_1'
    assert_equal 'tool_use', msg.meta[:finish_reason]
    assert_equal 'anthropic', msg.meta[:provider]
    assert_same ANTHROPIC_BODY, msg.meta[:raw]
  end

  def test_anthropic_parse_then_render_replays_the_same_blocks
    msg = W::Anthropic.parse(ANTHROPIC_BODY)
    wire = W::Anthropic.render([msg], model: 'claude-sonnet-4-5')['messages'][0]['content']

    expected = ANTHROPIC_BODY['content'].each_with_index.map do |b, i|
      b['type'] == 'tool_use' ? b.merge('id' => msg.content[i].id) : b
    end

    assert_equal expected, wire
  end

  def test_chat_completions_parse
    body = { 'model' => 'deepseek-reasoner',
             'choices' => [{ 'finish_reason' => 'tool_calls',
                             'message' => { 'role' => 'assistant', 'content' => 'ok', 'reasoning_content' => 'why',
                                            'tool_calls' => [{ 'id' => 'call_x', 'type' => 'function',
                                                               'function' => { 'name' => 'f',
                                                                               'arguments' => '{"a":1}' } }] } }],
             'usage' => { 'total_tokens' => 9 } }
    msg = W::ChatCompletions.parse(body, provider: 'deepseek')

    assert_equal 'why', msg.thinking
    assert_equal 'deepseek', msg.content[0].origin.provider
    assert_equal 'ok', msg.text
    assert_equal [{ 'a' => 1 }], msg.tool_calls.map(&:input)
    assert_equal 'call_x', msg.tool_calls[0].provider_id
    assert_equal 9, msg.meta[:usage].total_tokens
    assert_nil msg.meta[:usage].prompt_tokens, 'an unreported count is nil, not 0'
  end

  def test_gemini_parse
    body = { 'modelVersion' => 'gemini-2.5-flash',
             'candidates' => [{ 'finishReason' => 'STOP', 'content' => { 'parts' => [
               { 'text' => 'thinking...', 'thought' => true, 'thoughtSignature' => 'ts' },
               { 'text' => 'Sure.' },
               { 'functionCall' => { 'name' => 'weather', 'args' => { 'city' => 'Oslo' } } }
             ] } }] }
    msg = W::Gemini.parse(body)

    assert_equal 'thinking...', msg.thinking
    assert_equal 'ts', msg.content[0].signature
    assert_equal 'Sure.', msg.text
    assert_equal ['weather'], msg.tool_calls.map(&:name)
    assert_nil msg.tool_calls[0].provider_id
    assert_equal 'STOP', msg.meta[:finish_reason]
  end
end
