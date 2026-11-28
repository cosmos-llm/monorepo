# frozen_string_literal: true

require_relative 'test_helper'
require 'json'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'
require 'cosmos/llm/evaluate'

# The one-call critique path: a model plays the whole panel in one tagged
# reply, and the host re-scores it (cosmos-llm-rust-predict/tests/critique.rs).
class TestCritiqueTranscript < Minitest::Test
  include Cosmos::Llm::TestHelper

  P = Cosmos::Llm::Predict
  E = Cosmos::Llm::Evaluate
  T = P::Tagged
  RUST = File.expand_path('../../../rust/cosmos-llm-rust-predict/tests', __dir__)
  TRANSCRIPT = File.read(File.join(RUST, 'fixtures/critique_transcript.txt'), encoding: Encoding::UTF_8)

  # open-design's panel: the author is heard at weight 0.
  def theater
    seats = { 'designer' => 0.0, 'critic' => 0.4, 'brand' => 0.2, 'a11y' => 0.2, 'copy' => 0.2 }
    E::Panel.new(judges: seats.map { |role, weight| E::JudgeSpec.new(role: role, weight: weight) })
  end

  def transcript
    P::Critique.parse_transcript(theater, TRANSCRIPT)
  end

  def mismatch(round, claimed, actual)
    E::PanelWarning.composite_mismatch(round, claimed, actual)
  end

  def test_the_transcript_matches_the_rust_golden
    json = JSON.parse(File.read(File.join(RUST, 'golden/critique_transcript.json'), encoding: Encoding::UTF_8))

    assert_equal json, transcript.to_h
    assert_equal transcript, P::Critique::Transcript.from_h(json)
    assert_equal transcript, P::Critique::Transcript.from_json(JSON.generate(transcript))
  end

  def test_the_host_rescores_a_one_call_transcript
    t = transcript
    rounds = t.report.rounds

    assert_equal 2, rounds.length, 'the repeated round 1 is ignored'
    assert_equal [E::PanelWarning.round_not_open(1)], t.warnings

    # Round 1: only the critic scored; contrast 14 was clamped by the parser.
    assert_in_delta 6.4, rounds[0].composite
    assert_equal 2, rounds[0].must_fix_count
    assert_in_delta 10.0, rounds[0].judgments[1].dims['contrast']
    assert_includes rounds[0].warnings, E::PanelWarning.unknown_role('intern')
    assert_includes rounds[0].warnings, mismatch(1, 6.26, 6.4)

    # Round 2: (8.6*0.4 + 8*0.2) / 0.6 = 8.4, not the claimed 8.6.
    assert_in_delta 8.4, rounds[1].composite
    assert_equal 'ship', rounds[1].decision
    assert_equal [mismatch(2, 8.6, 8.4)], rounds[1].warnings, 'the SHIP claim of 8.4 matches'

    assert_equal 'converged', t.report.status.type
    assert_equal 2, t.ship.round
    assert_equal 'Moved the wordmark, fixed contrast.', t.ship.summary
    assert_includes t.final_artifact, '</ARTIFACT></SHIP>'
    assert_includes t.artifacts[1], 'class="cta"'
    refute_empty t.parser_warnings
  end

  def test_a_ship_for_a_round_that_never_closed_is_dropped
    reply = <<~TAGS
      <CRITIQUE_RUN scale="10">
        <ROUND n="1">
          <PANELIST role="designer"><ARTIFACT mime="text/plain">draft one</ARTIFACT></PANELIST>
          <PANELIST role="critic" score="9"><MUST_FIX>Cite a source.</MUST_FIX></PANELIST>
          <ROUND_END n="1" decision="ship"></ROUND_END>
        </ROUND>
        <ROUND n="2">
          <PANELIST role="critic" score="10"></PANELIST>
        </ROUND>
        <SHIP round="2" composite="10"><ARTIFACT mime="text/plain">draft two</ARTIFACT></SHIP>
      </CRITIQUE_RUN>
    TAGS
    t = P::Critique.parse_transcript(theater, reply)

    assert_equal 1, t.report.rounds.length, 'round 2 never closed'
    assert_equal 'revise', t.report.rounds[0].decision, 'the model said ship; a blocker says otherwise'
    assert_equal [E::PanelWarning.round_not_open(2)], t.warnings
    assert_nil t.ship
    assert_equal({ 'type' => 'fallback', 'kind' => 'ship_best' }, t.report.status.to_h)
    assert_equal 'draft one', t.final_artifact
  end

  def test_a_round_end_naming_another_round_is_flagged_on_its_round
    reply = '<CRITIQUE_RUN scale="10"><ROUND n="1"><PANELIST role="critic" score="9"></PANELIST>' \
            '<ROUND_END n="3" decision="ship"></ROUND_END></ROUND></CRITIQUE_RUN>'
    t = P::Critique.parse_transcript(theater, reply)

    assert_equal [E::PanelWarning.round_not_open(3)], t.report.rounds[0].warnings
    assert_equal 'ship', t.report.rounds[0].decision
    assert_nil t.final_artifact, 'no artifact was emitted'
  end

  def test_the_grammar_takes_its_roles_from_the_panel
    panel = E::Panel.new(judges: [E::JudgeSpec.new(role: 'critic', weight: 0.6),
                                  E::JudgeSpec.new(role: 'copy', weight: 0.4)])
    grammar = P::Critique.critique_grammar(panel)

    assert_same grammar, grammar.validate!
    assert_equal %w[critic copy], grammar.tag('PANELIST').attrs[0].type.values
    assert_equal %w[critic copy], P::Critique.critique_grammar(panel.to_h).tag('PANELIST').attrs[0].type.values
  end

  def test_a_streamed_reply_lowers_the_same_as_a_whole_one
    [7, :per_character, :per_word].each do |chunking|
      stub_replies(TRANSCRIPT, chunking: chunking)
      parser = T::StreamParser.new(P::Critique.critique_grammar(theater))
      events = []
      chunks = 0
      Cosmos::Llm.new(:scripted).stream(messages: [{ role: 'user', content: 'Run the panel.' }]) do |chunk|
        next unless chunk.text

        chunks += 1
        events.concat(parser.feed(chunk.text))
      end
      events.concat(parser.finish)

      assert_operator chunks, :>, 100, chunking.to_s

      assert_equal transcript, P::Critique.lower_transcript(theater, events), chunking.to_s
      clear_replies
    end
  end

  def test_a_reply_that_breaks_the_format_raises
    error = assert_raises(T::MalformedError) do
      P::Critique.parse_transcript(theater, '<CRITIQUE_RUN scale="10"><SHIP></SHIP></CRITIQUE_RUN>')
    end

    assert_equal 'malformed reply at byte 25: <SHIP> appeared before any </ROUND_END>', error.message
    assert_raises(T::StrictError) { P::Critique.parse_transcript(theater, TRANSCRIPT, strict: true) }
  end
end
