# frozen_string_literal: true

require 'test_helper'
require 'json'

module Cosmos
  module Llm
    module Context
      # Digests, drift and blame: the Rust goldens and digest.rs unit tests.
      class TestPlanDigest < Minitest::Test
        RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust-context/tests/golden', __dir__)

        def rust_golden(name) = JSON.parse(File.read(File.join(RUST_GOLDEN, "#{name}.json")))

        def plan(*pairs)
          PromptPlan.new(sections: pairs.map { |k, t| PromptSection.text(k, t) })
        end

        def changes(drift) = drift.changed.map { |c| [c.kind, c.index, c.change] }

        def test_digests_match_the_rust_goldens
          tiers = PromptPlan.from_h(rust_golden('prompt_plan_tiers'))
          agent = RunProfile.with_tools.with_mode('agent')
          before = tiers.prepare(agent)
          changed = tiers.sections.dup
          changed[5] = PromptSection.text(:memory, 'The user prefers tabs.')
          after = PromptPlan.new(sections: changed).prepare(agent)

          digest = after.digest
          drift = digest.diff(before.digest)
          blame = digest.attribute(TokenCounts.new(input: 1200, cache_write: 300, cache_read: 900))

          assert_equal rust_golden('digest_plan'), digest.to_h
          assert_equal rust_golden('digest_drift'), drift.to_h
          assert_equal rust_golden('digest_blame'), blame.to_h
          assert_equal digest, PlanDigest.from_h(digest.to_h)
          assert_equal drift, CacheDrift.from_h(drift.to_h)
          assert_equal blame, TokenBlame.from_h(blame.to_h)
          assert_equal([1200, 300, 900], %i[input cache_write cache_read].map { |f| blame.sections.sum(&f) })
        end

        def test_hashes_are_sixteen_hex_and_skip_empty_sections
          d = plan([:base, 'a'], [:reminder, ''], [:memory, 'b']).digest

          assert_equal 2, d.sections.size
          ([d.whole] + d.sections.map(&:text_hash)).each { |h| assert_match(/\A[0-9a-f]{16}\z/, h) }
          assert_equal 'ca978112ca1bbdca', d.sections[0].text_hash
          assert_equal 1, d.sections[0].bytes
        end

        def test_changing_one_section_names_exactly_that_section
          before = plan([:base, 'base'], [:instructions, 'run tests'], [:environment, 'cwd: /a']).digest
          after = plan([:base, 'base'], [:instructions, 'run tests'], [:environment, 'cwd: /b']).digest
          drift = after.diff(before)

          assert_equal :changed, drift.reason
          assert_equal [[:environment, 2, :changed]], changes(drift)
        end

        def test_reordering_is_reordered_not_changed
          before = plan([:memory, 'likes tabs'], [:skill, 'review skill']).digest
          after = plan([:skill, 'review skill'], [:memory, 'likes tabs']).digest

          assert_equal CacheDrift.miss(:reordered), after.diff(before)
        end

        def test_added_and_removed_sections_are_named
          before = plan([:base, 'base'], [:memory, 'one'], [:reminder, 'note']).digest
          after = plan([:base, 'base'], [:memory, 'zero'], [:memory, 'one']).digest

          assert_equal [[:memory, 1, :added], [:reminder, 2, :removed]], changes(after.diff(before))
        end

        def test_labels_and_sources_identify_sections
          before = PromptPlan.new(sections: [PromptSection.text(:instructions, 'a', source: '/x'),
                                             PromptSection.text(:instructions, 'b', source: '/y')])
          after = PromptPlan.new(sections: [PromptSection.text(:instructions, 'a', source: '/x'),
                                            PromptSection.text(:instructions, 'c', source: '/y', label: 'project')])
          drift = after.digest.diff(before.digest)

          assert_equal([['project', :added], ['/y', :removed]], drift.changed.map { |c| [c.label, c.change] })
        end

        def test_hit_and_missing_previous
          d = plan([:base, 'base']).digest

          assert_predicate d.diff(d), :hit?
          assert_predicate CacheDrift.between(d, d), :hit?
          assert_equal CacheDrift.no_previous, CacheDrift.between(d, nil)
          assert_equal({ 'status' => 'miss', 'reason' => 'new_session' }, CacheDrift.new_session.to_h)
          assert_equal({ 'status' => 'hit' }, CacheDrift.hit.to_h)
        end

        def test_same_sections_with_a_different_whole_is_unattributed
          d = plan([:base, 'base']).digest

          assert_equal CacheDrift.miss(:unattributed), d.diff(d.with(whole: '0' * 16))
        end

        def test_precedence_counts_and_stability_does_not
          a = PromptSection.text(:skill, 'x')
          h = ->(s) { PromptPlan.new(sections: [s]).digest.whole }

          refute_equal h[a], h[a.with(precedence: 'This wins.')]
          assert_equal h[a], h[a.with(stability: :turn)]
        end

        def test_blame_sums_exactly_and_the_remainder_goes_to_the_largest
          blame = plan([:base, 'aaa'], [:instructions, 'bbbbbbb'], [:memory, 'c'])
                  .digest.attribute(TokenCounts.new(input: 1001, cache_write: 13, cache_read: 7))

          assert_equal :proportional_by_section_bytes, blame.blame_method
          assert_equal [273, 637, 91], blame.sections.map(&:input)
          assert_equal [3, 9, 1], blame.sections.map(&:cache_write)
          assert_equal [1, 6, 0], blame.sections.map(&:cache_read)
        end

        def test_blame_ties_go_to_the_first_and_empty_plans_attribute_nothing
          blame = plan([:base, 'aa'], [:memory, 'bb']).digest.attribute(TokenCounts.new(input: 5))

          assert_equal [3, 2], blame.sections.map(&:input)
          assert_empty PromptPlan.new.digest.attribute(TokenCounts.new(input: 5)).sections
        end
      end
    end
  end
end
