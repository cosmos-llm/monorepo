# frozen_string_literal: true

require 'test_helper'
require 'webmock/minitest'

# Providers accept Message values in +messages:+ and lower them; legacy hashes
# keep working, and responses convert back with +to_message+.
class TestMessageProviders < Minitest::Test
  M = Cosmos::Llm::Message
  B = Cosmos::Llm::Block

  JSON_HEADERS = { 'Content-Type' => 'application/json' }.freeze

  def setup
    WebMock.disable_net_connect!
    @call = B::ToolUse.new(id: 'call_1', name: 'calc', input: { 'a' => 1 })
    @history = [M.system('Be brief.'), M.user('2+2?'), M.assistant([@call]), M.tool_result('call_1', '4')]
  end

  def teardown
    WebMock.reset!
  end

  def sent_body
    body = nil
    assert_requested(:post, /.*/) { |req| body = JSON.parse(req.body) }
    body
  end

  def test_anthropic_lowers_messages_and_returns_a_message
    stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return(
      status: 200, headers: JSON_HEADERS,
      body: { 'model' => 'claude-x', 'stop_reason' => 'end_turn', 'role' => 'assistant',
              'content' => [{ 'type' => 'text', 'text' => 'Four.' }] }.to_json
    )
    provider = Cosmos::Llm::Providers::Anthropic.new(api_key: 'k')
    response = provider.completion(model: 'claude-x', messages: @history)
    body = sent_body

    assert_equal 'Be brief.', body['system']
    assert_equal(%w[user assistant user], body['messages'].map { |m| m['role'] })
    assert_equal 'tool_result', body['messages'][2]['content'][0]['type']
    assert_equal 1024, body['max_tokens']
    assert_equal M.assistant('Four.').content, response.to_message.content
    assert_equal 'Four.', response.text
  end

  def test_openai_lowers_messages_and_returns_a_message
    stub_request(:post, 'https://api.openai.com/v1/chat/completions').to_return(
      status: 200, headers: JSON_HEADERS,
      body: { 'model' => 'gpt-4o', 'choices' => [{ 'finish_reason' => 'stop',
                                                   'message' => { 'role' => 'assistant',
                                                                  'content' => 'Four.' } }] }.to_json
    )
    response = Cosmos::Llm::Providers::OpenAI.new(api_key: 'k').completion(model: 'gpt-4o', messages: @history)
    body = sent_body

    assert_equal(%w[system user assistant tool], body['messages'].map { |m| m['role'] })
    assert_equal 'call_1', body['messages'][3]['tool_call_id']
    assert_equal 'Four.', response.to_message.text
    assert_equal 'openai', response.to_message.meta[:provider]
  end

  def test_google_lowers_messages_and_returns_a_message
    stub_request(:post, %r{generativelanguage\.googleapis\.com/v1beta/models/gemini-x:generateContent}).to_return(
      status: 200, headers: JSON_HEADERS,
      body: { 'candidates' => [{ 'content' => { 'parts' => [{ 'text' => 'Four.' }] } }] }.to_json
    )
    response = Cosmos::Llm::Providers::Google.new(api_key: 'k').completion(model: 'gemini-x', messages: @history)
    body = sent_body

    assert_equal 'Be brief.', body['systemInstruction']['parts'][0]['text']
    assert_equal(%w[user model user], body['contents'].map { |c| c['role'] })
    assert_equal 'calc', body['contents'][2]['parts'][0]['functionResponse']['name']
    assert_equal 'Four.', response.to_message.text
  end

  def test_legacy_hashes_pass_through_unchanged
    stub_request(:post, 'https://api.openai.com/v1/chat/completions').to_return(
      status: 200, headers: JSON_HEADERS, body: { 'choices' => [{ 'message' => { 'content' => 'hi' } }] }.to_json
    )
    raw = [{ role: 'user', content: [{ type: 'text', text: 'hi', extra: 'kept' }] }]
    Cosmos::Llm::Providers::OpenAI.new(api_key: 'k').completion(model: 'gpt-4o', messages: raw)

    assert_equal [{ 'role' => 'user', 'content' => [{ 'type' => 'text', 'text' => 'hi', 'extra' => 'kept' }] }],
                 sent_body['messages']
  end

  def test_client_lowers_for_providers_that_do_not
    stub_request(:post, 'https://api.groq.com/openai/v1/chat/completions').to_return(
      status: 200, headers: JSON_HEADERS, body: { 'choices' => [{ 'message' => { 'content' => 'Four.' } }] }.to_json
    )
    client = Cosmos::Llm::Client.new(:groq, api_key: 'k', model: 'llama')
    response = client.with_system('Extra.').completion(messages: @history.drop(1))
    body = sent_body

    assert_equal [{ 'role' => 'system', 'content' => 'Extra.' }], body['messages'].take(1)
    assert_equal(%w[system user assistant tool], body['messages'].map { |m| m['role'] })
    refute body.key?('system')
    assert_equal 'groq', response.to_message.meta[:provider]
  end
end
