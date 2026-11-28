# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module Tool
      # Completion.assess (lib/TODO/-1120), ported from the Rust
      # completion tests, and the shared goldens.
      class TestCompletion < Minitest::Test
        Protocol = Cosmos::Llm::Integrity::MarkerProtocol

        def evidence(text, **fields)
          CompletionEvidence.new(stop: :finished, final_text: text, finish_reason: 'stop', **fields)
        end

        # A done marker found at +offset+ of the visible text.
        def done_marker(offset, authenticated: true, fenced: false)
          Cosmos::Llm::Integrity::Marker.new(name: 'cosmos-done', offset: offset, authenticated: authenticated,
                                             fenced: fenced)
        end

        def assess(evidence) = Completion.assess(evidence)

        def test_max_tokens_is_truncated_even_when_the_text_looks_complete
          %w[max_tokens length MAX_OUTPUT_TOKENS].each do |reason|
            e = evidence('Everything is done. All tests pass.', finish_reason: reason)

            assert_equal Completion.new(type: :truncated, finish_reason: reason), assess(e)
          end
        end

        def test_a_run_that_did_not_finish_has_no_signal
          e = evidence('working on it').with(stop: :steps)

          assert_equal Completion.new(type: :no_signal, stop: :steps), assess(e)
        end

        def test_open_todos_are_unfinished
          assert_equal :unfinished, assess(evidence('done', open_todos: ['write tests'])).type
        end

        def test_a_closing_question_hands_control_back
          assert_equal :asked_user, assess(evidence("I fixed it.\n\nWant me to push?\n")).type
          assert_equal :done, assess(evidence("Usage:\n```\nwhat?\n```")).type
          assert_equal :done, assess(evidence('Is it? Yes. It works.')).type
        end

        def test_an_authenticated_marker_followed_by_text_is_done_authenticated
          e = evidence('aaaa Summary: fixed.', done_marker: 'cosmos-done', markers: [done_marker(4)])

          assert_equal :done_authenticated, assess(e).type
          # Nothing after it.
          assert_equal :no_signal, assess(e.with(final_text: 'aaaa')).type
        end

        def test_a_marker_inside_a_code_fence_is_ignored
          e = evidence("```\naaaa\n```\nThe marker looks like that.", done_marker: 'cosmos-done',
                                                                      markers: [done_marker(8, fenced: true)])

          assert_equal :no_signal, assess(e).type
        end

        def test_a_wrong_key_does_not_count
          e = evidence('aaaa done', done_marker: 'cosmos-done', markers: [done_marker(4, authenticated: false)])

          assert_equal :no_signal, assess(e).type
        end

        def test_complete_verdicts
          assert_equal([true, true, true, false],
                       %i[done done_authenticated asked_user no_signal].map { |t| Completion.new(type: t).complete? })
        end

        def test_evidence_reads_the_final_turn
          marker = done_marker(2).to_h
          events = [{ 'type' => 'turn_started', 'turn' => 1 }, { 'type' => 'text_delta', 'text' => 'old' },
                    { 'type' => 'turn_started', 'turn' => 2 }, { 'type' => 'text_delta', 'text' => 'ok' },
                    { 'type' => 'marker', 'marker' => marker }, { 'type' => 'text_delta', 'text' => ' bye' }]
          e = CompletionEvidence.from_events(events, stop: :finished)

          assert_equal ['ok bye', [marker]], [e.final_text, e.markers.map(&:to_h)]
        end

        def test_the_extractor_offset_drives_the_verdict
          x = Protocol.done.with_nonce('k').extractor
          out = x.feed(%(Fixed.<cosmos-done key="k"/> One file.))
          e = evidence(out.text + x.flush.text, done_marker: 'cosmos-done', markers: out.markers)

          assert_equal :done_authenticated, assess(e).type
        end

        def test_round_trips_the_rust_completion_evidence_golden
          hash = RustCrate.json(:tool, 'tests/golden/completion_evidence.json')
          e = CompletionEvidence.from_h(hash)

          assert_equal hash, e.to_h
          assert_equal :done_authenticated, assess(e).type
        end

        def test_round_trips_the_rust_run_verdict_golden
          RustCrate.json(:tool, 'tests/golden/run_verdict.json').each do |hash|
            assert_equal hash, RunVerdict.from_h(hash).to_h
          end
        end

        def test_reads_the_rust_integrity_events
          events = RustCrate.json(:tool, 'tests/golden/integrity_event.json')
          marker = events.find { |e| e['type'] == 'marker' }
          verdict = events.find { |e| e['type'] == 'run_verdict' }

          assert_equal marker['marker'], Cosmos::Llm::Integrity::Marker.from_h(marker['marker']).to_h
          assert_equal verdict['verdict'], RunVerdict.from_h(verdict['verdict']).to_h
          assert_predicate RunVerdict.from_h(verdict['verdict']), :success?
        end
      end
    end
  end
end
