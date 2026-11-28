# frozen_string_literal: true

require 'test_helper'
require 'json'

module Cosmos
  module Llm
    module Context
      # The PromptPlan IR against the Rust goldens and the Rust unit tests.
      class TestPromptPlan < Minitest::Test
        RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust-context/tests/golden', __dir__)

        def rust_golden(name) = JSON.parse(File.read(File.join(RUST_GOLDEN, "#{name}.json")))

        def text(kind, body, **) = PromptSection.text(kind, body, **)

        def plan(*sections) = PromptPlan.new(sections: sections)

        def texts(plan) = plan.sections.map(&:rendered)

        # Rust's `expected()` in tests/golden_ir.rs.
        def expected
          plan(text(:base, 'You are a coding agent.'),
               text(:tool_guidance, 'Prefer read before edit.'),
               text(:instructions, "Instructions from /repo/AGENTS.md:\n\nRun cargo test.",
                    source: '/repo/AGENTS.md', cache: :ephemeral),
               text(:environment, "<environment>\nWorking directory: /repo\n</environment>"))
        end

        # Rust's `tiers()`.
        def tiers
          plan(text(:reminder, 'The user asked for a short answer.'),
               text(:base, 'You are a coding agent.'),
               text(:tool_guidance, 'Prefer read before edit.'),
               text(:override, 'No tools are available. Answer in text.',
                    precedence: 'This overrides every rule below.', requires: ProfilePredicate.no_tools),
               text(:mode, 'Mode: ask.', requires: ProfilePredicate.mode('ask')),
               text(:memory, 'The user prefers two-space indents.'),
               text(:skill, 'Review the diff, then list findings.',
                    source: '/skills/review/SKILL.md', cache: :ephemeral,
                    precedence: 'Project instructions win over this skill.',
                    requires: ProfilePredicate.all(ProfilePredicate.tools,
                                                   ProfilePredicate.negate(ProfilePredicate.mode('ask')))),
               text(:instructions, 'Never commit secrets.', stability: :static, position: :tail))
        end

        def profile = RunProfile.text_only.with_mode('ask').with_modality('text')

        def assert_round_trip(golden, want, klass)
          assert_equal want, klass.from_h(golden)
          assert_equal golden, want.to_h
          assert_equal want, klass.from_h(JSON.parse(JSON.generate(want.to_h)))
        end

        def test_prompt_plan_golden
          assert_round_trip rust_golden('prompt_plan'), expected, PromptPlan
          assert_equal [2], expected.cache_breakpoints
        end

        def test_prompt_plan_tiers_golden
          assert_round_trip rust_golden('prompt_plan_tiers'), tiers, PromptPlan
          assert_round_trip rust_golden('run_profile'), profile, RunProfile

          assert_equal "This overrides every rule below.\nNo tools are available. Answer in text.\n\n" \
                       "You are a coding agent.\n\n" \
                       "The user prefers two-space indents.\n\n" \
                       "Mode: ask.\n\n" \
                       "The user asked for a short answer.\n\n" \
                       'Never commit secrets.', tiers.prepare(profile).render

          agent = tiers.prepare(RunProfile.with_tools.with_mode('agent'))

          assert_equal "You are a coding agent.\n\n" \
                       "Prefer read before edit.\n\n" \
                       "The user prefers two-space indents.\n\n" \
                       "Project instructions win over this skill.\nReview the diff, then list findings.\n\n" \
                       "The user asked for a short answer.\n\n" \
                       'Never commit secrets.', agent.render
          assert_equal [3], agent.cache_breakpoints
        end

        def test_run_profile_signals_serialize_sorted_as_in_rust
          p = RunProfile.with_tools.with_signals(%w[media deck media])

          assert_equal({ 'tools' => true, 'signals' => %w[deck media] }, p.to_h)
          assert ProfilePredicate.signal('media').holds?(p)
          assert_equal({ 'fired' => %w[deck media] }, rust_golden('signal_latch'))
        end

        def test_serde_shape_is_tagged_snake_case
          h = plan(text(:tool_guidance, 'x', cache: true)).to_h['sections'][0]

          assert_equal 'tool_guidance', h['kind']
          assert_equal 'text', h['content'][0]['type']
          assert_equal({ 'type' => 'ephemeral' }, h['cache'])
          assert_equal 'static', h['stability']
        end

        def test_new_fields_are_omitted_at_their_defaults
          assert_equal %w[content kind stability], text(:base, 'x').to_h.keys.sort
          h = text(:override, 'x', precedence: 'This wins.',
                                   requires: ProfilePredicate.negate(ProfilePredicate.tools)).to_h

          assert_equal 'head', h['position']
          assert_equal 'This wins.', h['precedence']
          assert_equal({ 'type' => 'not', 'of' => { 'type' => 'tools' } }, h['requires'])
          assert_equal({ 'tools' => false }, RunProfile.text_only.to_h)
        end

        def test_from_h_uses_serde_defaults_not_kind_defaults
          s = PromptSection.from_h('kind' => 'tool_guidance', 'stability' => 'static',
                                   'content' => [{ 'type' => 'text', 'text' => 'x' }])

          assert_predicate s.requires, :always?
          assert_equal :normal, PromptSection.from_h('kind' => 'override', 'stability' => 'static',
                                                     'content' => []).position
          assert_raises(ArgumentError) { PromptSection.from_h('kind' => 'base', 'content' => []) }
        end

        def test_unknown_block_types_are_skipped_with_a_warning
          s = nil
          _, err = capture_io do
            s = PromptSection.from_h('kind' => 'base', 'stability' => 'static',
                                     'content' => [{ 'type' => 'image' }, { 'type' => 'text', 'text' => 'a' }])
          end

          assert_equal 'a', s.rendered
          assert_match(/unknown prompt block type "image"/, err)
        end

        def test_render_skips_empty_sections
          assert_equal "a\n\nb", plan(text(:base, 'a'), text(:reminder, ''), text(:base, 'b')).render
        end

        def test_ordered_sorts_by_stability_keeping_insertion_order
          p = plan(text(:reminder, 'turn'), text(:mode, 'conversation'), text(:memory, 'session 1'),
                   text(:base, 'static 1'), text(:instructions, 'session 2'), text(:rule_pack, 'static 2'))

          assert_equal ['static 1', 'static 2', 'session 1', 'session 2', 'conversation', 'turn'], texts(p.ordered)
        end

        def test_head_goes_above_static_and_tail_goes_last
          p = plan(text(:base, 'base'), text(:instructions, 'binding', position: :tail),
                   text(:reminder, 'turn'), text(:override, 'no tools'))
          ordered = p.ordered

          assert_equal ['no tools', 'base', 'turn', 'binding'], texts(ordered)
          assert_equal :head, ordered.sections[0].position
        end

        def test_head_with_turn_stability_is_an_error
          p = plan(text(:base, 'base'), text(:override, 'x', stability: :turn))
          err = assert_raises(PlanError) { p.ordered }

          assert_equal [1, :override], [err.index, err.kind]
          refute_predicate p, :valid?
          assert_predicate plan(text(:reminder, 'x', position: :tail)), :valid?
        end

        def test_text_only_profile_drops_tool_sections
          p = plan(text(:base, 'base'), text(:tool_guidance, 'tools'), text(:memory, 'memory'),
                   text(:instructions, 'instructions'),
                   text(:override, 'no tools here', requires: ProfilePredicate.no_tools))

          assert_equal ['no tools here', 'base', 'memory', 'instructions'], texts(p.prepare(RunProfile.text_only))
          assert_equal %w[base tools memory instructions], texts(p.prepare(RunProfile.with_tools))
        end

        def test_predicates_combine
          ask = RunProfile.with_tools.with_mode('ask').with_modality('text')
          artifact = ProfilePredicate.all(ProfilePredicate.tools, ProfilePredicate.negate(ProfilePredicate.mode('ask')))
          any = ProfilePredicate.any(ProfilePredicate.no_tools, ProfilePredicate.mode('ask'))

          assert ProfilePredicate.always.holds?(ask)
          assert ProfilePredicate.mode('ask').holds?(ask)
          refute ProfilePredicate.mode('agent').holds?(ask)
          assert ProfilePredicate.modality('text').holds?(ask)
          refute ProfilePredicate.modality('image').holds?(ask)
          refute artifact.holds?(ask)
          assert artifact.holds?(RunProfile.with_tools.with_mode('agent'))
          assert any.holds?(ask)
          refute any.holds?(RunProfile.with_tools)
        end

        def test_precedence_renders_as_the_first_line
          s = text(:skill, "Use the skill's workflow.",
                   precedence: 'The design system wins tokens; the skill wins workflow.')

          assert_equal "The design system wins tokens; the skill wins workflow.\nUse the skill's workflow.", s.rendered
        end

        def test_section_sizes_and_token_estimate
          p = plan(text(:base, 'abcde'), text(:memory, 'é'))

          assert_equal [[:base, 5], [:memory, 2]], p.section_sizes
          assert_equal 3, p.token_estimate # ceil(5/4) + ceil(1/4)
        end

        def test_to_s_formats
          assert_equal expected.render, expected.to_s
          assert_equal expected, PromptPlan.from_json(expected.to_s(:json))
          assert_raises(RendererNotFoundError) { expected.to_s(:xml) }
        end

        def test_to_messages_puts_each_system_section_in_its_own_block
          msgs = expected.to_messages

          assert_equal 1, msgs.size
          assert_equal :system, msgs[0].role
          assert_equal expected.sections.map(&:rendered), msgs[0].content.map(&:text)
          assert_equal [nil, nil, :ephemeral, nil], msgs[0].content.map(&:cache)
        end

        def test_roles_are_a_ruby_extension_written_only_when_set
          p = plan(text(:base, 'sys'), text(:instructions, 'q1', role: :user), text(:instructions, 'q2', role: :user),
                   text(:instructions, 'a', role: :assistant))

          assert_equal 'user', p.to_h['sections'][1]['role']
          refute p.to_h['sections'][0].key?('role')
          assert_equal p, PromptPlan.from_h(p.to_h)
          assert_equal 'sys', p.render
          assert_equal([[:system, 1], [:user, 2], [:assistant, 1]],
                       p.to_messages.map { |m| [m.role, m.content.size] })
          # Ordering moves only system sections; the conversation keeps its order.
          assert_equal %w[sys q1 q2 a], texts(plan(*p.sections.rotate).ordered)
        end
      end
    end
  end
end
