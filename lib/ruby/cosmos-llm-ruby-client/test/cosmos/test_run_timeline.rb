# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'cosmos/llm/test_helper'

# Each test replays a short event script and then checks several marks.
# rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/ClassLength

# RunTimeline mirrors the Rust timeline (cosmos-llm-rust-tool/src/timeline.rs)
# and round-trips its golden file.
class TestRunTimeline < Minitest::Test
  RunTimeline = Cosmos::Llm::RunTimeline
  GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust-tool/tests/golden/run_timeline.json', __dir__)

  def ms(count) = count * 1000

  def started(id) = { 'type' => 'tool_started', 'call_id' => id }

  def finished(id)
    { 'type' => 'tool_finished', 'call_id' => id,
      'result' => { 'content' => [{ 'type' => 'text', 'text' => 'ok' }], 'is_error' => false } }
  end

  def turn_finished(stop = 'end_turn') = { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => stop } }

  # The Rust golden's fixture: startup, a two-second approval wait, a
  # tool, then a finished turn.
  def golden_run
    t = RunTimeline.new
    t.observe_at({ 'type' => 'turn_started', 'turn' => 1 }, ms(12))
    t.observe_at({ 'type' => 'thinking_delta', 'text' => '' }, ms(240))
    t.observe_at({ 'type' => 'text_delta', 'text' => 'On it.' }, ms(410))
    t.observe_at({ 'type' => 'approval_requested', 'request' => { 'call_id' => 'call_1', 'tool' => 'bash' } }, ms(500))
    t.observe_at({ 'type' => 'approval_resolved', 'call_id' => 'call_1', 'decision' => { 'type' => 'allow' } },
                 ms(2500))
    t.observe_at(started('call_1'), ms(2510))
    t.observe_at(finished('call_1'), ms(3010))
    t.observe_at(turn_finished, ms(3200))
    t.seal(ms(3205))
  end

  def test_the_rust_golden_round_trips
    json = JSON.parse(File.read(GOLDEN))
    assert_equal json, RunTimeline.from_h(json).to_h
    assert_equal json, JSON.parse(RunTimeline.from_h(json).to_json)
  end

  def test_the_same_events_build_the_rust_golden
    assert_equal JSON.parse(File.read(GOLDEN)), golden_run.to_h
    assert_equal RunTimeline.from_json(File.read(GOLDEN)), golden_run
  end

  def test_the_golden_blames_the_approval
    t = golden_run
    assert_equal :approval_wait, t.bottleneck.name
    assert_equal 500_000, t.tool_occupancy.duration_us
    assert_equal ms(398), t.time_to_first_token
  end

  def test_overlapping_tools_occupy_their_union
    t = RunTimeline.new
    t.observe_at({ 'type' => 'turn_started', 'turn' => 1 }, 0)
    t.observe_at({ 'type' => 'text_delta', 'text' => 'go' }, 0)
    t.observe_at(started('a'), 0)
    t.observe_at(started('b'), ms(500))
    t.observe_at(finished('a'), ms(1000))
    t.observe_at(finished('b'), ms(1500))
    t.observe_at(turn_finished, ms(1500))
    t.seal(ms(1500))

    occupancy = t.tool_occupancy
    assert_equal 1_500_000, occupancy.duration_us, 'not the 2s sum'
    assert_equal :interval_union_clipped_v1, occupancy.method
    assert_equal ms(1500), t.phases.find { |p| p.name == :tool_execution }.duration_us
    assert_equal :tool_execution, t.bottleneck.name
  end

  def test_empty_thinking_deltas_are_not_visible_output
    t = RunTimeline.new
    t.observe_at({ type: :turn_started, turn: 1 }, ms(5))
    5.times { |i| t.observe_at({ type: :thinking_delta, text: '' }, ms(100 + (i * 100))) }
    t.observe_at({ type: :text_delta, text: 'Hi' }, ms(800))

    assert_equal ms(100), t.mark(:first_model_event)
    assert_equal ms(800), t.mark(:first_token)
    assert_equal ms(800), t.mark(:first_visible_output)
    assert_equal ms(795), t.time_to_first_token
    assert_equal ms(800), t.time_to_first_visible_output
  end

  def test_tool_arguments_are_a_token_but_not_visible
    t = RunTimeline.new
    t.observe_at({ 'type' => 'turn_started', 'turn' => 1 }, 0)
    t.observe_at({ 'type' => 'tool_call_started', 'call_id' => 'a', 'name' => 'read' }, ms(10))
    t.observe_at({ 'type' => 'tool_call_args_delta', 'call_id' => 'a', 'delta' => '{}' }, ms(20))
    assert_equal ms(10), t.mark(:first_tool_call)
    assert_equal ms(20), t.mark(:first_token)
    assert_nil t.mark(:first_visible_output)
  end

  def test_producer_time_wins_for_a_tool_reported_after_it_ended
    t = RunTimeline.new
    t.observe_at({ 'type' => 'turn_started', 'turn' => 1 }, 0)
    t.observe_at({ 'type' => 'text_delta', 'text' => 'x' }, 0)
    t.observe_at(finished('a'), ms(2000), produced_us: ms(1000))
    t.seal(ms(2000))
    assert_equal ms(1000), t.mark(:first_tool_start)
    assert_equal 1_000_000, t.tool_occupancy.duration_us
  end

  def test_a_stalled_run_reports_where_it_stopped
    t = RunTimeline.new
    assert_equal :startup, t.last_phase
    t.observe_at({ 'type' => 'turn_started', 'turn' => 1 }, 0)
    assert_equal :first_event_wait, t.last_phase
    t.observe_at({ 'type' => 'text_delta', 'text' => 'x' }, ms(10))
    t.observe_at(started('a'), ms(20))
    assert_equal :tool_execution, t.last_phase
    t.observe_at({ 'type' => 'tool_output_delta', 'call_id' => 'a', 'chunk' => '..' }, ms(520))
    assert_equal 500_000, t.tool_occupancy.duration_us, 'an open interval runs to the latest event'
    t.observe_at(finished('a'), ms(600))
    assert_equal :stream_output, t.last_phase
  end

  def test_phases_partition_the_run
    t = RunTimeline.new
    t.observe_at({ 'type' => 'turn_started', 'turn' => 1 }, ms(100))
    t.observe_at({ 'type' => 'text_delta', 'text' => 'x' }, ms(300))
    t.observe_at(started('a'), ms(400))
    t.observe_at(finished('a'), ms(700))
    t.observe_at(turn_finished, ms(900))
    t.seal(ms(1000))
    phases = t.phases
    assert_equal t.total_us, phases.sum(&:duration_us)
    assert_equal %i[startup first_event_wait stream_output tool_execution finalize], phases.map(&:name)
    assert_equal ms(300), phases[2].duration_us
    assert_equal({ 'name' => 'stream_output', 'duration_us' => 300_000 }, phases[2].to_h)
  end

  def test_first_marks_keep_the_first_and_finalize_keeps_the_last
    t = RunTimeline.new
    t.stamp(:first_token, ms(5)).stamp(:first_token, ms(9))
    t.stamp(:finalize_start, ms(5)).stamp(:finalize_start, ms(9))
    assert_equal ms(5), t.mark(:first_token)
    assert_equal ms(9), t.mark(:finalize_start)
  end
end

# Retries, the recorder's clock and the bus event.
class TestRunTimelineRecording < Minitest::Test
  RunTimeline = Cosmos::Llm::RunTimeline

  def ms(count) = count * 1000

  def turn_finished = { 'type' => 'turn_finished', 'turn' => 1, 'stop' => { 'type' => 'end_turn' } }

  # A retried run is one timeline: the second attempt's turns start at 1
  # again, and its last turn moves finalize_start past the first error.
  def test_attempts_share_one_timeline
    t = RunTimeline.new
    t.observe_at({ 'type' => 'turn_started', 'turn' => 1 }, ms(10))
    t.observe_at({ 'type' => 'error', 'message' => 'boom', 'retryable' => true }, ms(100))
    assert_equal :finalize, t.last_phase
    t.observe_at({ 'type' => 'turn_started', 'turn' => 1 }, ms(300))
    assert_equal :first_event_wait, t.last_phase
    t.observe_at({ 'type' => 'text_delta', 'text' => 'ok' }, ms(500))
    t.observe_at(turn_finished, ms(600))
    t.seal(ms(610))
    assert_equal ms(10), t.mark(:model_call_start)
    assert_equal ms(490), t.time_to_first_token
    assert_equal ms(600), t.mark(:finalize_start)
  end

  def test_the_recorder_reads_an_injected_clock
    now = 1_000_000
    rec = RunTimeline::Recorder.new(clock: -> { now })
    rec.observe('type' => 'turn_started', 'turn' => 1)
    now += 250_000
    rec << { 'type' => 'text_delta', 'text' => 'Hi' }
    now += 50_000
    sealed = rec.finish
    assert_equal 250_000, sealed.time_to_first_token
    assert_equal 300_000, sealed.mark(:run_end)
    assert rec.sealed?
    now += 1
    rec.observe('type' => 'text_delta', 'text' => 'late')
    assert_equal sealed, rec.finish, 'sealed once'
  end

  def test_the_bus_event_carries_the_timeline
    seen = []
    bus = Cosmos::Llm::Instrumentation::Bus.new
    Cosmos::Llm.instrumenter = bus
    bus.subscribe('timeline') { |e| seen << e }
    timeline = RunTimeline.from_json(File.read(TestRunTimeline::GOLDEN))
    Cosmos::Llm::Instrumentation::TimelineEvent.emit(timeline)
    event = Cosmos::Llm::Instrumentation::Event.from_h(JSON.parse(seen.first.to_json))
    assert_equal timeline, event[:timeline]
  ensure
    Cosmos::Llm::Instrumentation.reset!
  end
end

# A Chat feeds a recorder the same events Tool::Loop logs.
class TestChatTimeline < Minitest::Test
  include Cosmos::Llm::TestHelper

  # A clock that moves 10ms each time it is read.
  def ticking_clock
    now = 0
    -> { now += 10_000 }
  end

  def test_a_streamed_ask_stamps_the_first_token
    stub_replies reply(thinking('Hmm.'), 'Hello there')
    chat = Cosmos::Llm::Chat.new(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'))
                            .with_timeline(Cosmos::Llm::RunTimeline::Recorder.new(clock: ticking_clock))
    chat.ask('Hi') { |_chunk| nil }
    t = chat.timeline.finish

    %i[model_call_start first_model_event first_token first_visible_output finalize_start run_end].each do |m|
      assert t.mark(m), "#{m} stamped"
    end
    assert_operator t.mark(:model_call_start), :<, t.mark(:first_token)
    assert_operator t.mark(:first_token), :<=, t.mark(:finalize_start)
  end

  def test_tools_the_chat_runs_are_intervals
    echo = Class.new do
      def to_anthropic_schema = { name: 'echo', description: 'Echoes', input_schema: { type: 'object' } }
      def name = 'echo'
      def call(_input) = 'ok'
    end.new
    stub_replies tool_call(:echo, text: 'a'), 'done'
    recorder = Cosmos::Llm::RunTimeline::Recorder.new(clock: ticking_clock)
    chat = Cosmos::Llm::Chat.new(client: Cosmos::Llm.new(:openai, model: 'gpt-4o')).with_tools(echo)
                            .with_timeline(recorder)
    chat.ask('go')
    t = chat.timeline.finish

    assert_equal 1, t.tools.size
    refute_nil t.tools.first.end_us
    assert_operator t.tool_occupancy.duration_us, :>, 0
    assert t.mark(:first_tool_result)
    assert_equal 1, t.marks.values_at(:first_visible_output).compact.size
  end

  def test_no_timeline_by_default
    stub_replies 'hi'
    chat = Cosmos::Llm::Chat.new(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'))
    chat.ask('Hi')
    assert_nil chat.timeline
  end
end
# rubocop:enable Metrics/AbcSize, Metrics/MethodLength, Metrics/ClassLength
