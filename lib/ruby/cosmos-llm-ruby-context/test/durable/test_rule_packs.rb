# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'tmpdir'

module Cosmos
  module Llm
    module Context
      # Rule packs (1104) against the Rust goldens and the unit tests in
      # rule_pack.rs.
      class TestRulePacks < Minitest::Test
        RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust-context/tests/golden', __dir__)

        def rust_golden(name) = JSON.parse(File.read(File.join(RUST_GOLDEN, "#{name}.json")))

        def assert_round_trip(golden, want, klass)
          assert_equal want, klass.from_h(golden)
          assert_equal golden, want.to_h
          assert_equal want, klass.from_h(JSON.parse(JSON.generate(want.to_h)))
        end

        def pack(slug, body) = RulePack.new(slug: slug, body: body)

        def set
          RuleSet.new.with_pack(pack('typography', 'Use a modular scale.'))
                 .with_pack(pack('contrast', 'Keep text at 4.5:1.'))
                 .with_pack(pack('anti-slop', 'No emoji icons.').with_check(CheckRef.new(id: 'slop/p0')))
        end

        # Rust's `rule_set()` and `rule_request()` in tests/golden_ir.rs.
        def golden_set
          RuleSet.new.with_pack(pack('typography', 'Use a modular scale.'))
                 .with_pack(pack('anti-slop', 'No emoji as icons.').with_check(CheckRef.new(id: 'anti-slop/p0')))
                 .with_pack(pack('contrast', 'Keep body text at 4.5:1.'))
                 .with_root('/repo/.cosmos/rules')
                 .with_future('motion')
        end

        def golden_request
          RuleRequest.new.with_requires('typography', 'motion').with_applies('contrast', 'anti-slop')
                     .with_invariants('typography').exempt('contrast')
        end

        def test_rule_pack_goldens
          assert_round_trip rust_golden('rule_set'), golden_set, RuleSet
          assert_round_trip rust_golden('rule_request'), golden_request, RuleRequest
          # The root does not exist, so `motion` is missing but listed as future.
          resolved = golden_set.resolve(golden_request, mode: :strict)
          assert_round_trip rust_golden('resolved_rules'), resolved, ResolvedRules

          plan = PromptPlan.new.with_section(PromptSection.text(:base, 'Base.')).with_section(resolved.to_section)
          ordered = plan.prepare(RunProfile.with_tools)
          assert_equal %i[rule_pack static], [ordered.sections[1].kind, ordered.sections[1].stability]
        end

        def test_an_exemption_removes_a_pack_both_requires_and_applies_named
          req = RuleRequest.new.with_requires('typography', 'contrast').with_applies('contrast', 'anti-slop')
                           .exempt('contrast')
          r = set.resolve(req)
          assert_equal %w[typography anti-slop], r.slugs
          assert_equal ['contrast'], r.exempted
          assert_empty r.missing
          assert_equal [CheckRef.new(id: 'slop/p0')], r.checks
        end

        def test_exemptions_also_remove_invariants
          assert_empty set.resolve(RuleRequest.new.with_invariants('typography').exempt('typography')).packs
        end

        def test_slugs_are_normalised_and_deduplicated
          req = RuleRequest.new.with_requires(' Typography ', 'typography').with_applies('../etc/passwd', '-x', '')
                           .with_invariants('TYPOGRAPHY')
          r = set.resolve(req)
          assert_equal ['typography'], r.slugs
          assert_equal ['../etc/passwd', '-x', ''], r.invalid
        end

        def test_a_missing_pack_is_reported_and_does_not_raise_in_lenient_mode
          r = set.resolve(RuleRequest.new.with_requires('typography', 'motion', 'grid'))
          assert_equal ['typography'], r.slugs
          assert_equal %w[motion grid], r.missing
        end

        def test_strict_mode_fails_with_every_missing_slug_listed
          req = RuleRequest.new.with_requires('motion', 'typography', 'grid').with_applies('Bad Slug')
          err = assert_raises(RuleError) { set.resolve(req, mode: :strict) }
          assert_equal [%w[motion grid], ['Bad Slug']], [err.missing, err.invalid]
          assert_equal 'unresolved rule packs: motion, grid; malformed rule pack slugs: Bad Slug', err.message
          # A listed forward reference is allowed.
          r = set.with_future('motion').resolve(RuleRequest.new.with_requires('motion', 'typography'), mode: :strict)
          assert_equal ['motion'], r.missing
          assert_raises(ArgumentError) { set.resolve(req, mode: :loose) }
        end

        def write_roots(dir_a, dir_b)
          File.write(File.join(dir_a, 'grid.md'), 'Grid from a.')
          File.write(File.join(dir_b, 'grid.md'), 'Grid from b.')
          File.write(File.join(dir_b, 'motion.md'), "---\nchecks:\n  - motion/duration\n---\n\nKeep it under 300ms.\n")
          File.write(File.join(dir_b, 'empty.md'), "\n")
        end

        def test_roots_are_searched_in_order_after_memory
          Dir.mktmpdir do |a|
            Dir.mktmpdir do |b|
              write_roots(a, b)
              req = RuleRequest.new.with_requires('grid', 'motion', 'typography', 'empty')
              r = set.with_root(a).with_root(b).resolve(req)
              assert_equal %w[grid motion typography], r.slugs
              assert_equal ['Grid from a.', File.join(a, 'grid.md')], [r.packs[0].body, r.packs[0].source]
              assert_equal ['Keep it under 300ms.', [CheckRef.new(id: 'motion/duration')]],
                           [r.packs[1].body, r.packs[1].checks]
              assert_equal ['empty'], r.missing
            end
          end
        end

        def test_resolved_lowers_to_one_rule_pack_section
          s = set.resolve(RuleRequest.new.with_requires('typography', 'contrast')).to_section
          assert_equal [:rule_pack, Rules::LABEL], [s.kind, s.label]
          assert_equal "#{Rules::DEFAULT_PRECEDENCE}\n### typography\n\nUse a modular scale.\n\n---\n\n" \
                       "### contrast\n\nKeep text at 4.5:1.", s.rendered
          assert_nil ResolvedRules.new.to_section
          assert_equal 'Brand wins.', set.resolve(RuleRequest.new.with_requires('contrast'))
                                         .to_section(precedence: 'Brand wins.').precedence
        end

        def test_frontmatter
          p = RulePack.parse('slop', "---\nchecks: [anti-slop/p0, \"b\"]\nother: x\n---\nNo emoji icons.\n")
          assert_equal %w[anti-slop/p0 b], p.checks.map(&:id)
          assert_equal 'No emoji icons.', p.body
          assert_equal ['a'], RulePack.parse('x', "\uFEFF---\nchecks: a\n---\nBody").checks.map(&:id)
          p = RulePack.parse('x', "---\nchecks: [a]\nno close")
          assert_empty p.checks
          assert p.body.start_with?('---')
        end
      end
    end
  end
end
