# frozen_string_literal: true

require 'test_helper'
require 'json'

module Cosmos
  module Llm
    module Context
      # Intent signals (1102) against the Rust goldens, the shared detector
      # cases and the Rust unit tests in signal.rs.
      class TestSignals < Minitest::Test
        RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust-context/tests/golden', __dir__)

        def rust_golden(name) = JSON.parse(File.read(File.join(RUST_GOLDEN, "#{name}.json")))

        def assert_round_trip(golden, want, klass)
          assert_equal want, klass.from_h(golden)
          assert_equal golden, want.to_h
          assert_equal want, klass.from_h(JSON.parse(JSON.generate(want.to_h)))
        end

        def deck
          IntentSignal.new(name: 'deck', detector: Detector.regex('\b(slides?|deck|presentation|keynote)\b', 'i'))
                      .gating(SectionKey.labelled(:skill, 'deck'))
        end

        def media
          IntentSignal.new(name: 'media', detector: Detector.any_of('image', 'video'))
                      .gating(SectionKey.labelled(:skill, 'media'))
        end

        def plan
          PromptPlan.new
                    .with_section(PromptSection.text(:base, 'You design things.'))
                    .with_section(PromptSection.text(:skill, 'Deck framework: 20K of rules.', label: 'deck'))
                    .with_section(PromptSection.text(:tool_guidance, 'Read first.'))
                    .with_section(PromptSection.text(:instructions, 'Run the tests.', source: '/repo/AGENTS.md'))
                    .with_section(PromptSection.text(:mode, 'Mode: agent.'))
                    .with_section(PromptSection.text(:reminder, 'Turn note.'))
                    .gate_on_signals([deck, media])
        end

        def prompt(latch) = plan.prepare(RunProfile.with_tools.with_signals(latch.fired))

        # Rust's `signals()` and `utterances()` in tests/golden_ir.rs.
        def golden_signals
          [IntentSignal.new(name: 'deck', detector: Detector.regex('\b(slides?|deck|presentation)\b', 'i'))
                       .gating(SectionKey.labelled(:skill, 'deck')),
           IntentSignal.new(name: 'media', detector: Detector.any_of('image', 'video', 'audio'))
                       .gating(SectionKey.kind(:reminder))]
        end

        def golden_utterances
          [Utterance.user('Make a deck from these notes.'), Utterance.assistant('Here are the slides.'),
           Utterance.new(role: :tool, text: 'notes.md: 40 lines'),
           Utterance.user('Context window is 90% full.', synthetic: true)]
        end

        def test_intent_signal_goldens
          golden = rust_golden('intent_signals')
          assert_equal golden_signals.length, golden.length
          golden.zip(golden_signals).each { |g, w| assert_round_trip g, w, IntentSignal }
          golden = rust_golden('utterances')
          golden.zip(golden_utterances).each { |g, w| assert_round_trip g, w, Utterance }

          update = SignalLatch.new.update(golden_utterances, golden_signals)
          assert_equal ['deck'], update.newly_fired
          latch = update.latch.update([Utterance.user('Add an image.')], golden_signals).latch
          assert_round_trip rust_golden('signal_latch'), latch, SignalLatch
          profile = RunProfile.with_tools.with_signals(latch.fired)
          assert ProfilePredicate.signal('media').holds?(profile)
          assert_equal({ 'tools' => true, 'signals' => %w[deck media] }, profile.to_h)
        end

        def test_detector_cases_shared_with_rust
          cases = rust_golden('detector_cases')
          refute_empty cases
          cases.each_with_index do |c, i|
            detector = Detector.from_h(c['detector'])
            assert_equal c['matches'], detector.matches?('case', c['text']),
                         "case #{i}: #{c['detector'].inspect} on #{c['text'].inspect}"
          end
        end

        def test_assistant_text_does_not_fire
          turns = [Utterance.user('Tidy the README.'), Utterance.assistant('Want slides too?'),
                   Utterance.new(role: :tool, text: 'slides.md: 3 matches'),
                   Utterance.user('Make a deck from this.').as_synthetic]
          update = SignalLatch.new.update(turns, [deck])
          refute_predicate update, :changed?
          assert_empty update.latch.fired
        end

        def test_user_authored_text_from_client_messages
          msgs = [Message.user('Fix the build.'), Message.assistant('I could also make slides.'),
                  Message.tool_result('t1', 'slides.md'),
                  Message.new(role: :user, content: 'Context is 90% full.', meta: { synthetic: true }),
                  Message.new(role: :user, content: [Llm::Block::Text.new(text: 'Thanks.'),
                                                     Llm::Block::ToolResult.new(tool_use_id: 't2', content: 'deck')])]
          assert_equal "Fix the build.\nThanks.", Signals.user_authored_text(msgs)
          assert_equal %i[user assistant tool user user tool], Utterance.from_messages(msgs).map(&:role)
          refute_predicate SignalLatch.new.update(msgs, [deck]), :changed?
        end

        def test_fired_signal_stays_on
          first = SignalLatch.new.update([Utterance.user('Turn this into SLIDES')], [deck, media])
          assert_equal ['deck'], first.newly_fired
          second = first.latch.update([Utterance.user('Now fix the typo.')], [deck, media])
          refute_predicate second, :changed?
          assert second.latch.has?('deck')
          assert_equal first.latch, second.latch
        end

        def test_bad_regex_is_an_error
          err = assert_raises(SignalError) do
            SignalLatch.new.update([Utterance.user('hi')], [IntentSignal.new(name: 'x', detector: Detector.regex('('))])
          end
          assert_equal :bad_pattern, err.reason
          assert err.message.start_with?('signal x: bad pattern: ')
          bad_flag = IntentSignal.new(name: 'x', detector: Detector.regex('a', 'q'))
          err = assert_raises(SignalError) { bad_flag.fires?('a') }
          assert_equal :bad_flag, err.reason
          assert_equal "signal x: unknown regex flag 'q'", err.message
        end

        def test_a_custom_detector_runs_but_does_not_serialize
          sig = IntentSignal.new(name: 'long', detector: Detector.custom { |t| t.length > 10 })
          assert_equal ['long'], SignalLatch.new.update([Utterance.user('a long request')], [sig]).newly_fired
          assert_raises(ArgumentError) { sig.to_h }
        end

        def test_gating_combines_with_existing_requirements
          p = PromptPlan.new.with_section(PromptSection.text(:tool_guidance, 'Deck tools.'))
                        .gate_on_signals([
                                           IntentSignal.new(name: 'deck', detector: Detector.any_of('deck'))
                                                       .gating(SectionKey.kind(:tool_guidance)),
                                           IntentSignal.new(name: 'pitch', detector: Detector.any_of('pitch'))
                                                       .gating(SectionKey.kind(:tool_guidance))
                                         ])
          s = p.sections[0]
          assert_equal :conversation, s.stability
          want = ProfilePredicate.all(ProfilePredicate.tools,
                                      ProfilePredicate.any(ProfilePredicate.signal('deck'),
                                                           ProfilePredicate.signal('pitch')))
          assert_equal want, s.requires
          assert s.requires.holds?(RunProfile.with_tools.with_signal('pitch'))
          refute s.requires.holds?(RunProfile.text_only.with_signal('pitch'))
          refute s.requires.holds?(RunProfile.with_tools)
        end

        def test_section_key_matches_label_then_source
          key = SectionKey.labelled(:instructions, '/repo/AGENTS.md')
          assert key.matches?(PromptSection.text(:instructions, 'x', source: '/repo/AGENTS.md'))
          refute key.matches?(PromptSection.text(:instructions, 'x', source: '/repo/AGENTS.md', label: 'agents'))
          refute key.matches?(PromptSection.text(:instructions, 'x'))
          refute key.matches?(PromptSection.text(:skill, 'x', source: '/repo/AGENTS.md'))
        end

        # The cache test: a newly latched section changes the prompt once,
        # after the stable prefix, and never again.
        def test_latch_keeps_the_cached_prefix_stable
          signals = [deck, media]
          history = [Utterance.user('Clean up the copy.')]

          t1 = SignalLatch.new.update(history, signals)
          p1 = prompt(t1.latch)
          d1 = p1.digest
          refute_includes p1.render, 'Deck framework'

          history += [Utterance.assistant('Done. I could also build slides.'),
                      Utterance.user('Yes, build the presentation.')]
          t2 = t1.latch.update(history, signals)
          assert_predicate t2, :changed?
          p2 = prompt(t2.latch)
          d2 = p2.digest

          drift = d2.diff(d1)
          refute_predicate drift, :hit?
          assert_equal :changed, drift.reason
          assert_equal 1, drift.changed.length
          change = drift.changed[0]
          assert_equal [:added, 'deck'], [change.change, change.label]
          at = change.index
          assert_equal 3, at, 'after base, tool guidance and instructions'
          assert_equal d1.sections[0...at], d2.sections[0...at]
          prefix = p1.sections[0...at].map(&:rendered).join("\n\n")
          assert p2.render.start_with?(prefix)

          # Later turns that never mention it keep it: a hit, not a flap.
          history += [Utterance.assistant('Here is the outline.'), Utterance.user('Fix the typo on page two.')]
          t3 = t2.latch.update(history.last(1), signals)
          refute_predicate t3, :changed?
          assert_predicate prompt(t3.latch).digest.diff(d2), :hit?

          # Without the latch, detecting on the latest turn alone drops the
          # section again: the miss the latch exists to prevent.
          fresh = SignalLatch.new.update(history.last(1), signals)
          drift = prompt(fresh.latch).digest.diff(d2)
          refute_predicate drift, :hit?
          assert_equal :removed, drift.changed[0].change
        end

        def test_serde_shape
          h = deck.to_h
          assert_equal 'regex', h['detector']['type']
          assert_equal 'skill', h['gates'][0]['kind']
          assert_equal({ 'role' => 'user', 'text' => 'x' }, Utterance.user('x').to_h)
          assert_equal({}, SignalLatch.new.to_h)
          assert_equal({ 'type' => 'regex', 'pattern' => 'a' }, Detector.regex('a').to_h)
        end
      end
    end
  end
end
