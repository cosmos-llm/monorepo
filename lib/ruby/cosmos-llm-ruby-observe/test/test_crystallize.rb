# frozen_string_literal: true

require_relative 'test_helper'

# Run crystallization (tests/crystallize.rs, and the source packet golden).
class TestCrystallize < Minitest::Test
  O = Cosmos::Llm::Observe

  def test_the_packet_matches_the_rust_golden
    messages = [[:user, 'Rename the flag, then tell bob@example.com'],
                [:tool, 'call bash {"command":"rg old_flag"}'],
                [:tool, 'src/cli.rs:12: old_flag'],
                [:assistant, 'Renamed old_flag to new_flag in src/cli.rs.']]
    caps = O::CrystallizeCaps.new(max_messages: 3, max_chars: 20)
    packet = O::SourcePacket.from_messages('run-1', messages, prompt: 'Rename the flag',
                                                              summary: 'Renamed old_flag to new_flag.', caps: caps)
    json = RustCrate.json('tests/golden/source_packet.json')

    assert_equal json, packet.to_h
    assert_equal packet, O::SourcePacket.from_h(json)
  end

  def test_a_forty_message_run_keeps_the_last_eight_each_capped
    messages = Array.new(40) { |i| [i.even? ? :user : :assistant, format('%<i>02d %<y>s', i: i, y: 'y' * (2500 + i))] }
    p = O::SourcePacket.from_messages('run-40', messages, prompt: 'Tidy the changelog', summary: 'Done.')

    assert_equal 8, p.messages.length
    assert_equal((32..39).map(&:to_s), p.messages.map { |m| m.text[0, 2] })
    assert(p.messages.all? { |m| m.truncated && m.text.length == 2000 })
    assert_equal 32, p.compression.dropped_messages
    assert_equal 'run-40', p.compression.preserved_source_id
    assert_equal (8 * 500) + 5 + 2, p.compression.after_tokens
    assert_operator p.compression.after_tokens, :<, p.compression.before_tokens
  end

  def test_short_runs_are_kept_whole_and_everything_is_masked
    p = O::SourcePacket.from_messages('r', [[:user, 'mail bob@example.com']], prompt: 'at /home/eve/x')

    assert_equal 'mail [REDACTED:email]', p.messages.first.text
    refute p.messages.first.truncated
    assert_equal 'at [REDACTED:local_path]', p.prompt
    assert_equal 0, p.compression.dropped_messages
    assert_equal p.compression.before_tokens, p.compression.after_tokens
    assert_equal p.id,
                 O::SourcePacket.from_messages('r', [[:user, 'mail bob@example.com']], prompt: 'at /home/eve/x').id
  end

  def test_heads_count_characters_not_bytes
    assert_equal ['hé', true], O::SourcePacket.head('héllo', 2)
    assert_equal ['hé', false], O::SourcePacket.head('hé', 2)
  end

  def events(completion)
    out = (1..20).flat_map do |turn|
      [{ 'type' => 'turn_started', 'turn' => turn }, { 'type' => 'text_delta', 'text' => "turn #{turn}" },
       { 'type' => 'tool_call_ready', 'call_id' => "c#{turn}", 'name' => 'mcp__crm__find',
         'input' => { 'email' => 'bob@example.com' }, 'origin' => { 'type' => 'native' } },
       { 'type' => 'tool_finished', 'call_id' => "c#{turn}",
         'result' => { 'content' => [{ 'type' => 'text', 'text' => 'carol@example.com, salary 1' }],
                       'is_error' => false } }]
    end
    out + [{ 'type' => 'turn_started', 'turn' => 21 },
           { 'type' => 'text_delta', 'text' => 'All done for dave@example.com' },
           { 'type' => 'run_verdict', 'verdict' => { 'completion' => completion } }]
  end

  def test_a_successful_run_becomes_a_redacted_packet
    p = O::Crystallize.from_run('run-1', 'Look up bob@example.com', events({ 'type' => 'done' }))
    text = JSON.generate(p)

    assert_equal 8, p.messages.length
    assert_equal 'All done for [REDACTED:email]', p.summary
    assert_equal 'Look up [REDACTED:email]', p.prompt
    refute_includes text, 'example.com'
    refute_includes text, 'salary'
    assert_includes text, '[REDACTED:tool_output:mcp]'
  end

  def test_an_unfinished_run_is_not_crystallized
    assert_nil O::Crystallize.from_run('run-1', nil, events({ 'type' => 'unfinished', 'todos' => ['x'] }))
    assert_nil O::Crystallize.from_run('run-1', nil, events({ 'type' => 'done' })[0..-2])
  end
end
