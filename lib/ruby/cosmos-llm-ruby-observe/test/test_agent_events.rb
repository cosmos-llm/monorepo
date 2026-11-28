# frozen_string_literal: true

require_relative 'test_helper'

# AgentEventRedactor against the Rust events.rs unit tests.
class TestAgentEventRedactor < Minitest::Test
  Observe = Cosmos::Llm::Observe

  def redactor = @redactor ||= Observe::AgentEventRedactor.new

  def redact(event) = redactor.redact_event(event)

  def test_tool_events_follow_the_policy
    assert_equal 'bash', redact('type' => 'tool_call_started', 'call_id' => 'a', 'name' => 'bash')['name']
    out = redact('type' => 'tool_output_delta', 'call_id' => 'a', 'chunk' => 'ls /home/eve/x')
    assert_equal 'ls [REDACTED:local_path]', out['chunk']

    redact('type' => 'tool_call_started', 'call_id' => 'b', 'name' => 'mcp__corp__hr')
    fin = redact('type' => 'tool_finished', 'call_id' => 'b',
                 'result' => { 'content' => [{ 'type' => 'text', 'text' => 'salary: 1' }], 'is_error' => false })
    assert_equal '[REDACTED:tool_output:mcp]', fin['result']['content'][0]['text']

    unseen = redact('type' => 'tool_call_args_delta', 'call_id' => 'zzz', 'delta' => '{"a":1}')
    assert_equal '[REDACTED:tool_input:unknown_tool]', unseen['delta'], 'a call never announced is dropped'
    assert_equal 1, redactor.counts['tool_output']
    assert_equal 1, redactor.counts['tool_input']
  end

  def test_markers_and_verdicts_are_redacted
    marker = redact('type' => 'marker', 'marker' => { 'name' => 'cosmos-done', 'authenticated' => true, 'offset' => 0,
                                                      'attrs' => { 'note' => 'mail bob@example.com' } })
    assert_equal 'mail [REDACTED:email]', marker['marker']['attrs']['note']
    assert_equal true, marker['marker']['authenticated']

    verdict = redact('type' => 'run_verdict',
                     'verdict' => { 'completion' => { 'type' => 'unfinished', 'todos' => ['mail bob@example.com'] },
                                    'deliverable' => { 'status' => 'entry_missing', 'path' => '/home/eve/out.md' } })
    assert_equal 'mail [REDACTED:email]', verdict['verdict']['completion']['todos'][0]
    assert_equal 'entry_missing', verdict['verdict']['deliverable']['status']
    assert_equal '[REDACTED:local_path]', verdict['verdict']['deliverable']['path']
  end

  def test_backend_events_are_redacted_too
    started = redact('type' => 'tool_call_started', 'call_id' => 'a', 'name' => 'write',
                     'origin' => { 'type' => 'backend', 'id' => 'claude', 'tool' => 'mcp__corp__secret' })
    assert_equal({ 'type' => 'backend', 'id' => 'claude', 'tool' => 'mcp' }, started['origin'])
    target = redact('type' => 'tool_call_target', 'call_id' => 'a', 'path' => '/home/eve/notes.md')
    assert_equal '[REDACTED:local_path]', target['path']
    assert_equal 'mcp', redact('type' => 'tool_in_flight', 'call_id' => 'b', 'name' => 'mcp__crm__find')['name']
    unseen = redact('type' => 'tool_call_target', 'call_id' => 'zzz', 'path' => 'a.rs')
    assert_equal '[REDACTED:tool_input:unknown_tool]', unseen['path']

    tokens = { 'type' => 'thinking_tokens', 'tokens' => 12 }
    assert_equal tokens, redact(tokens)
    raw = redact('type' => 'raw', 'source' => 'codex', 'value' => { 'token' => 'sk-live' })
    assert_equal '[REDACTED:raw_frame]', raw['value']
    reseeded = redact('type' => 'session_reseeded', 'backend' => 'claude',
                      'reasons' => ['model_changed', 'token sk-live-123'])
    assert_equal ['model_changed', '[REDACTED:reseed_reason]'], reseeded['reasons']
  end

  def test_input_events_are_redacted
    asked = redact('type' => 'input_requested',
                   'request' => { 'id' => 'c1', 'kind' => 'choice', 'prompt' => 'Email bob@example.com?',
                                  'schema' => { 'enum' => ['/home/eve/a', 'b'] }, 'default' => 'carol@example.com',
                                  'detail' => { 'path' => '/home/eve/notes.md' } })['request']
    assert_equal 'Email [REDACTED:email]?', asked['prompt']
    assert_equal '[REDACTED:local_path]', asked['schema']['enum'][0]
    assert_equal '[REDACTED:email]', asked['default']
    assert_equal '[REDACTED:local_path]', asked['detail']['path']

    answered = redact('type' => 'input_resolved', 'request_id' => 'c1',
                      'response' => { 'values' => { 'email' => 'dave@example.com', 'n' => 3 },
                                      'responded_by' => 'user' })
    assert_equal({ 'email' => '[REDACTED:email]', 'n' => 3 }, answered['response']['values'])
    failed = redact('type' => 'input_failed', 'request_id' => 'c1',
                    'error' => { 'type' => 'declined', 'reason' => 'ask erin@example.com' })
    assert_equal 'ask [REDACTED:email]', failed['error']['reason']
  end

  # The input events Tool::Loop writes: an id-only request field passes, a
  # validation message is masked, and a timeout carries nothing to redact.
  def test_loop_input_events_are_redacted
    asked = redact('type' => 'input_requested',
                   'request' => { 'id' => 'c1/1', 'key' => 'palette', 'kind' => 'form', 'call_id' => 'c1',
                                  'prompt' => 'Path?', 'schema' => nil, 'scope' => 'run', 'on_timeout' => 'abort' })
    assert_equal %w[c1/1 c1 palette run], asked['request'].values_at('id', 'call_id', 'key', 'scope')
    assert_nil asked['request']['schema']
    invalid = redact('type' => 'input_failed', 'request_id' => 'c1/1',
                     'error' => { 'type' => 'invalid', 'message' => 'got /home/eve/x' })
    assert_equal 'got [REDACTED:local_path]', invalid['error']['message']
    timed = { 'type' => 'input_failed', 'request_id' => 'c2/1', 'error' => { 'type' => 'timed_out', 'after_ms' => 5 } }
    assert_equal timed, redact(timed)
    skipped = { 'type' => 'input_resolved', 'request_id' => 'c3/1',
                'response' => { 'values' => nil, 'responded_by' => 'timeout' } }
    assert_equal skipped, redact(skipped)
  end

  def test_text_is_lexically_redacted_and_unknown_events_masked
    r = Observe::AgentEventRedactor.new(policy: Observe::PayloadPolicy.new)
    assert_equal 'mail [REDACTED:email]',
                 r.redact_event('type' => 'text_delta', 'text' => 'mail bob@example.com')['text']
    turn = { 'type' => 'turn_started', 'turn' => 1 }
    assert_equal turn, r.redact_event(turn)
    warned = r.redact_event('type' => 'loop_warned', 'detection' => { 'reminder' => 'stop reading /home/eve/x' })
    assert_equal 'stop reading [REDACTED:local_path]', warned['detection']['reminder']
  end

  def test_approval_requests_follow_the_policy
    out = redact('type' => 'approval_requested',
                 'request' => { 'call_id' => 'c9', 'tool' => 'mcp__crm__send', 'input' => { 'to' => 'x' },
                                'preview' => 'send to x', 'hints' => { 'read_only' => false } })['request']
    assert_equal 'mcp', out['tool']
    assert_equal '[REDACTED:tool_input:mcp]', out['input']
    assert_equal '[REDACTED:tool_input:mcp]', out['preview']
    assert_equal({ 'read_only' => false }, out['hints'])
  end
end
