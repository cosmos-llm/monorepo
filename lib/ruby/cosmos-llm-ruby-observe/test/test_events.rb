# frozen_string_literal: true

require_relative 'test_helper'

class TestEvents < Minitest::Test
  Observe = Cosmos::Llm::Observe

  def setup
    @events = Observe::EventRedactor.new
  end

  def test_text_is_redacted
    assert_equal [:text, 'mail [REDACTED:email]'], @events.redact_event(:text, 'mail bob@example.com')
  end

  def test_unlisted_tool_is_dropped_and_renamed
    kind, payload = @events.redact_event(:tool, { name: 'mcp__crm__lookup', input: { email: 'bob@example.com' },
                                                  result: 'Bob, VIP' })
    assert_equal :tool, kind
    assert_equal({ name: 'mcp', input: '[REDACTED:tool_input:mcp]', result: '[REDACTED:tool_output:mcp]' }, payload)
    assert_equal({ 'tool_input' => 1, 'tool_output' => 1 }, @events.counts)
  end

  def test_listed_tool_is_masked
    _, payload = @events.redact_event('tool', { 'name' => 'bash', 'input' => { 'command' => 'cat /home/a/.env' },
                                                'result' => 'TOKEN=sk-lf-1234567890abcdef1234' })
    assert_equal({ 'name' => 'bash', 'input' => { 'command' => 'cat [REDACTED:local_path]' },
                   'result' => 'TOKEN=[REDACTED:langfuse]' }, payload)
  end

  def test_other_kinds_redact_every_string
    _, payload = @events.redact_event(:note, { detail: ['bob@example.com', 3] })
    assert_equal({ detail: ['[REDACTED:email]', 3] }, payload)
  end

  def test_wrap
    seen = []
    on_event = @events.wrap(->(kind, payload) { seen << [kind, payload] })
    on_event.call(:text, 'key sk-lf-1234567890abcdef1234')
    assert_equal [[:text, 'key [REDACTED:langfuse]']], seen
    assert_equal({ 'langfuse' => 1 }, @events.counts)
  end
end
