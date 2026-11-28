# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module Tool
      # Stored read-only calls that refresh their data without the model.
      class TestReplay < Minitest::Test
        R = Replay

        def define(name, effect: :read_only, billable: false, &run)
          Tool.define(name, register: false) do
            parameter :repo, type: :string
            effect effect if effect
            billable billable
            execute(&run)
          end
        end

        def registry
          Registry.new.tap do |reg|
            reg.register(define(:repo_stats) { |p| { 'repo' => p[:repo], 'stars' => 42, 'forks' => 3 } })
            reg.register(define(:issues) { '{"items":[{"n":1,"title":"bug"},{"n":2,"title":"docs"}]}' })
            reg.register(define(:slow) { sleep 2 })
            reg.register(define(:post_comment, effect: :mutating) { 'posted' })
            reg.register(define(:unmarked, effect: nil) { '?' })
            reg.register(define(:paid_search, billable: true) { ['hit'] })
            reg.register(define(:broken) { raise 'upstream 503' })
          end
        end

        def read_only(id, tool, **)
          R::ReplayableCall.new(id: id, tool: tool, args: { 'repo' => 'a/b' }, effect: :read_only, **)
        end

        def mapping(*paths, transform: :identity)
          paths = paths.map { |from, to| R::DataPath.new(from: from, to: to) }
          R::OutputMapping.new(paths: paths, transform: transform)
        end

        def test_a_mutating_tool_is_refused_and_never_runs
          ran = false
          reg = registry.tap { |r| r.register(define(:delete_all, effect: :mutating) { ran = true }) }
          calls = [read_only('a', 'delete_all'), read_only('b', 'post_comment'), read_only('c', 'unmarked'),
                   R::ReplayableCall.new(id: 'd', tool: 'repo_stats', effect: :mutating), read_only('e', 'no_such')]
          refusals = R.refresh(calls, reg).map { |r| r.status.refusal.to_h }

          refute ran
          assert_equal ([{ 'type' => 'not_read_only', 'effect' => 'mutating' }] * 2) +
                       [{ 'type' => 'not_read_only', 'effect' => 'unknown' },
                        { 'type' => 'not_read_only', 'effect' => 'mutating' },
                        { 'type' => 'unknown_tool', 'tool' => 'no_such' }], refusals
        end

        def test_a_billable_tool_needs_permission
          calls = [read_only('s', 'paid_search')]

          assert_equal :billable, R.refresh(calls, registry).first.status.refusal.type
          assert_equal ['hit'], R.refresh(calls, registry, allow_billable: true).first.data
        end

        def calls_with_a_slow_one
          [read_only('stats', 'repo_stats', mapping: mapping(%w[/stars /value], transform: :metric_summary)),
           read_only('slow', 'slow'), read_only('issues', 'issues', mapping: mapping(transform: :compact_table)),
           read_only('broken', 'broken')]
        end

        def test_a_timeout_on_one_source_leaves_the_others_refreshed
          out = R.refresh(calls_with_a_slow_one, registry, per_call_ms: 100)

          assert_equal %w[stats slow issues broken], out.map(&:id)
          assert_equal 42, out[0].data['value']
          assert_equal({ 'type' => 'timed_out', 'limit' => 'per_call', 'after_ms' => 100 }, out[1].status.to_h)
          assert_equal [2, { 'n' => 2, 'title' => 'docs' }], [out[2].data['count'], out[2].data['rows'][1]]
          assert_match(/503/, out[3].status.message)
        end

        def test_the_total_limit_stops_what_is_still_running
          out = R.refresh([read_only('slow', 'slow'), read_only('stats', 'repo_stats')], registry,
                          per_call_ms: 5_000, total_ms: 100)

          assert_equal({ 'type' => 'timed_out', 'limit' => 'total', 'after_ms' => 100 }, out[0].status.to_h)
          assert out[1].data
        end

        def test_a_tools_own_timeout_is_a_per_call_timeout
          tool = Tool.define(:sleepy, register: false) do
            effect :read_only
            timeout 0.05
            execute { sleep 1 }
          end
          status = R.refresh([read_only('z', 'sleepy')], [tool]).first.status

          assert_equal [:timed_out, :per_call, 50], [status.type, status.limit, status.after_ms]
        end

        def test_a_recorded_call_refreshes_to_the_same_shape
          tool = registry.get(:repo_stats)
          rec = R::ReplayableCall.record('stats', tool, { 'repo' => 'a/b' }, '{"repo":"a/b","stars":40,"forks":3}',
                                         mapping(%w[/stars /repo/stars], %w[/watchers /repo/watchers]))

          assert_equal [{ 'repo' => { 'stars' => 40 } }, ['/watchers'], :read_only],
                       [rec.data, rec.missing_paths, rec.call.effect]
          assert_equal({ 'type' => 'refreshed', 'data' => { 'repo' => { 'stars' => 42 } },
                         'missing_paths' => ['/watchers'] }, R.refresh([rec.call], registry).first.status.to_h)
        end

        def test_recording_refuses_a_mutating_call_or_a_failure
          refusal = ->(tool, outcome) { assert_raises(R::Refused) { R::ReplayableCall.record('x', tool, {}, outcome) } }

          assert_equal :not_read_only, refusal.call(registry.get(:post_comment), 'ok').refusal.type
          assert_equal :failed_outcome, refusal.call(registry.get(:repo_stats), Outcome.error('boom')).refusal.type
        end

        def test_a_bad_pointer_is_a_mapping_refusal
          call = read_only('m', 'repo_stats', mapping: mapping(%w[stars /x]))

          assert_equal({ 'type' => 'mapping', 'error' => { 'type' => 'bad_pointer', 'pointer' => 'stars' } },
                       R.refresh([call], registry).first.status.refusal.to_h)
        end

        def test_writing_through_a_scalar_is_not_an_object
          error = assert_raises(R::Refused) { mapping(%w[/a /x], %w[/b /x/y]).apply({ 'a' => 1, 'b' => 2 }) }

          assert_equal :not_an_object, error.refusal.error.type
        end

        def test_options_take_the_defaults
          opts = R::Options.from_h('per_call_ms' => 5)

          assert_equal [5, 120_000, 4, false], opts.to_h.values_at('per_call_ms', 'total_ms', 'max_concurrent',
                                                                   'allow_billable')
        end
      end

      # The fixed transforms.
      class TestReplayTransforms < Minitest::Test
        T = Replay::Transforms

        def test_compact_table_keeps_scalar_columns_and_humanizes_labels
          table = T.compact_table({ 'results' => [{ 'userName' => 'a', 'tags' => [1], 'n' => 1 }, { 'n' => 2 }] })

          assert_equal [{ 'key' => 'userName', 'label' => 'User Name' }, { 'key' => 'n', 'label' => 'N' }],
                       table['columns']
          assert_equal [{ 'userName' => 'a', 'n' => 1 }, { 'userName' => nil, 'n' => 2 }], table['rows']
          assert_equal [2, false], [table['count'], table['truncated']]
        end

        def test_compact_table_truncates
          table = T.compact_table(Array.new(150) { |i| { 'i' => i } })

          assert_equal [150, 100, true], [table['count'], table['rows'].size, table['truncated']]
        end

        def test_metric_summary_finds_the_headline
          assert_equal({ 'label' => 'Stars', 'value' => 42, 'unit' => 'stars', 'source' =>
                         { 'name' => 'Stars', 'total' => 42, 'unit' => 'stars' } },
                       T.metric_summary({ 'repo' => { 'name' => 'Stars', 'total' => 42, 'unit' => 'stars' } }))
          assert_equal 3, T.metric_summary([1, 2, 3])['value']
          assert_equal({ 'label' => 'Metric', 'value' => '', 'source' => nil }, T.metric_summary(nil))
        end
      end

      # The IRs against the Rust golden files.
      class TestReplayGoldens < Minitest::Test
        def test_replayable_calls_round_trip
          list = RustCrate.json(:tool, 'tests/golden/replayable_call.json')

          assert_equal(list, list.map { |h| Replay::ReplayableCall.from_h(h).to_h })
        end

        def test_replay_results_round_trip
          list = RustCrate.json(:tool, 'tests/golden/replay_result.json')

          assert_equal(list, list.map { |h| Replay::Result.from_h(h).to_h })
        end
      end
    end
  end
end
