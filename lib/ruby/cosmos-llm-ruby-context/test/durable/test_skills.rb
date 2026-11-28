# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'tmpdir'
require 'fileutils'

module Cosmos
  module Llm
    module Context
      # The skill registry IRs against the Rust goldens, and the Rust tests
      # (cosmos-llm-agent-core/tests/skills.rs and the unit tests in skill.rs).
      class TestSkills < Minitest::Test
        RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-agent-core/tests/golden', __dir__)

        def rust_golden(name) = JSON.parse(File.read(File.join(RUST_GOLDEN, "#{name}.json")))

        def setup
          @base = Dir.mktmpdir('skills')
        end

        def teardown
          FileUtils.remove_entry(@base)
        end

        def write(rel, text)
          path = File.join(@base, rel)
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, text)
        end

        def skill(description, extra, body) = "---\ndescription: #{description}\n#{extra}---\n#{body}\n"

        def roots
          SkillRegistry.new
                       .with_root(File.join(@base, 'project'), :project)
                       .with_root(File.join(@base, 'user'), :user)
                       .with_root(File.join(@base, 'builtin'), :builtin)
        end

        def spec(id, description, body) = SkillSpec.new(id: id, description: description, body: body)

        def assert_round_trip(golden, want, klass)
          assert_equal want, klass.from_h(golden)
          assert_equal golden, want.to_h
          assert_equal want, klass.from_h(JSON.parse(JSON.generate(want.to_h)))
        end

        # Rust's `skill_registry` in tests/golden_ext.rs.
        def test_skill_registry_golden
          want = [SkillRegistry.new,
                  SkillRegistry.new
                               .with_root('/repo/.cosmos/skills', :project)
                               .with_root('/home/me/.config/cosmos/skills', :user)
                               .with_root('/opt/app/skills', :builtin)
                               .with_alias('slides', 'deck')]
          golden = rust_golden('skill_registry')
          assert_equal want.length, golden.length
          golden.zip(want).each { |g, w| assert_round_trip g, w, SkillRegistry }
        end

        # Rust's `skill_set`.
        def test_skill_set_golden
          api = spec('api', 'Call the API', "Check `references/api.md` first.\n")
                .with_root('/repo/.cosmos/skills/api', :project)
                .with_side_files(['references/api.md', 'scripts/check.sh'])
          deck = spec('deck', 'Slide decks', "Use 16:9.\n").with_root('/opt/app/skills/deck', :builtin)
                                                           .with(aliases: ['slides'], allowed_tools: %w[read write])
          set = SkillSet.new.with_skill(api).with_skill(deck).with_alias('slides', 'deck')
                        .with_skill(spec('api', 'Older API', 'x').with_root('/opt/app/skills/api', :builtin))
                        .with(workspace: '/repo')
          golden = rust_golden('skill_set')
          assert_equal 1, golden.length
          assert_round_trip golden[0], set, SkillSet
          assert_equal ['references/api.md'], set.get('api').preflight
        end

        def test_a_project_skill_shadows_a_builtin_and_a_hidden_user_skill_does_not
          write 'builtin/review/SKILL.md', skill('Built-in review', '', 'builtin')
          write 'project/review/SKILL.md', skill('Project review', '', 'project')
          write 'builtin/deck/SKILL.md', skill('Built-in deck', '', 'builtin deck')
          write 'user/deck/SKILL.md', skill('Hidden deck', "hidden: true\n", 'user deck')

          loaded = roots.load(workspace: @base)
          assert_empty loaded.warnings
          set = loaded.set
          assert_equal %w[deck review], set.ids
          assert_equal :project, set.get('review').origin
          assert_equal 'project', set.get('review').body.strip
          # Hiding the user's deck did not delete the built-in one.
          assert_equal :builtin, set.get('deck').origin
          assert_equal 'builtin deck', set.get('deck').body.strip

          assert_equal 1, set.shadowed.length
          shadow = set.shadowed[0]
          assert_equal ['review', :builtin, :project], [shadow.id, shadow.origin, shadow.by]
        end

        def test_an_aliased_id_resolves_with_one_deprecation_warning
          write 'builtin/deck/SKILL.md', skill('Slide decks', "aliases: [slides]\n", 'Use 16:9.')
          write 'builtin/pdf/SKILL.md', skill('PDFs', '', 'Use A4.')
          set = roots.with_alias('documents', 'pdf').load(workspace: @base).set

          r = set.resolve('slides')
          assert_equal 'deck', r.skill.id
          assert_equal %w[slides deck], [r.deprecated.from, r.deprecated.to]
          assert_equal 'skill "slides" was renamed to "deck"; use the new id', r.deprecated.to_s
          assert_equal 'pdf', set.resolve('documents').skill.id
          assert_nil set.resolve('deck').deprecated
        end

        def test_a_registry_alias_naming_a_real_skill_is_ignored
          write 'builtin/a/SKILL.md', skill('A', '', 'a')
          write 'builtin/b/SKILL.md', skill('B', '', 'b')
          loaded = roots.with_alias('a', 'b').load
          assert_equal 1, loaded.warnings.length
          assert_includes loaded.warnings[0], 'ignored'
          assert_equal 'a', loaded.set.resolve('a').skill.id
        end

        def test_a_body_naming_a_side_file_gets_a_preflight_line_and_a_preamble
          write 'project/api/SKILL.md', skill('Call the API', '', 'Check `references/api.md` for the endpoints.')
          write 'project/api/references/api.md', 'GET /items'
          write 'project/api/scripts/check.sh', 'echo ok'
          write 'project/api/.secret', 'hidden'
          write 'project/plain/SKILL.md', skill('Plain', '', 'No files.')

          set = roots.load(workspace: @base).set
          api = set.get('api')
          assert_equal ['references/api.md', 'scripts/check.sh'], api.side_files
          assert_equal ['references/api.md'], api.preflight
          assert_equal "Pre-flight (do this before any other tool): Read project/api/references/api.md.\n" \
                       "Skill folder: project/api (absolute: #{File.join(@base, 'project/api')}). " \
                       "Paths in this skill are relative to it.\n" \
                       "Known side files: references/api.md, scripts/check.sh\n\n" \
                       "Check `references/api.md` for the endpoints.\n",
                       set.lowered(api)
          # No side files: no preamble, no pre-flight.
          assert_equal "No files.\n", set.get('plain').lowered(@base)
        end

        def test_side_files_skip_symlinks_out_of_the_folder
          write 'project/api/SKILL.md', skill('API', '', 'See notes.md.')
          write 'project/api/notes.md', 'the notes'
          write 'secret.txt', 'do not read'
          File.symlink(File.join(@base, 'secret.txt'), File.join(@base, 'project/api/leak.md'))
          api = roots.load.set.get('api')
          assert_equal ['notes.md'], api.side_files
        end

        def test_read_side_file_reads_only_listed_files
          write 'project/api/SKILL.md', skill('API', '', 'See notes.md.')
          write 'project/api/notes.md', 'the notes'
          write 'secret.txt', 'do not read'
          set = roots.load.set
          api = set.get('api')
          assert_equal 'the notes', set.read_side_file(api, 'notes.md')
          assert_equal 'the notes', set.read_side_file(api, './notes.md')

          ['../../secret.txt', '/etc/passwd', 'SKILL.md', '../../etc/passwd'].each do |bad|
            err = assert_raises(SkillError) { set.read_side_file(api, bad) }
            assert_equal :unknown_file, err.reason
            assert_includes err.message, 'its files: notes.md', bad
          end
        end

        def test_a_listed_file_swapped_for_a_symlink_is_refused
          write 'project/api/SKILL.md', skill('API', '', 'See notes.md.')
          write 'project/api/notes.md', 'the notes'
          write 'secret.txt', 'do not read'
          set = roots.load.set
          notes = File.join(@base, 'project/api/notes.md')
          File.delete(notes)
          File.symlink(File.join(@base, 'secret.txt'), notes)
          err = assert_raises(SkillError) { set.read_side_file(set.get('api'), 'notes.md') }
          assert_equal :unreadable, err.reason
          assert_includes err.message, 'outside the skill folder'
        end

        def test_side_files_over_the_cap_are_cut
          write 'project/big/SKILL.md', skill('Big', '', 'See big.txt.')
          write 'project/big/big.txt', "#{'a' * (Skills::MAX_SIDE_FILE_BYTES - 1)}é tail"
          set = roots.load.set
          text = set.read_side_file(set.get('big'), 'big.txt')
          assert text.valid_encoding?
          assert_equal "#{'a' * (Skills::MAX_SIDE_FILE_BYTES - 1)}\n[truncated]", text
        end

        def test_invalid_skills_are_warnings_and_the_rest_load
          write 'project/bad/SKILL.md', "---\nhidden: maybe\n---\nbody\n"
          write 'project/empty/SKILL.md', 'no frontmatter'
          write 'project/long/SKILL.md', skill('x' * 1025, '', 'body')
          write 'project/good/SKILL.md', skill('Good', '', 'ok')
          write 'project/not-a-skill/README.md', 'x'
          loaded = roots.load
          assert_equal ['good'], loaded.set.ids
          assert_equal 3, loaded.warnings.length, loaded.warnings.inspect
          bad, empty, long = loaded.warnings
          assert_includes bad, 'bad/SKILL.md: frontmatter does not match a skill: `hidden` must be true or false'
          assert_includes empty, 'a skill needs a `description`'
          assert_includes long, 'over 1024 characters'
        end

        def test_frontmatter_preflight_wins_even_when_empty
          s = SkillSpec.from_markdown('x', '/s/x', :user, "---\ndescription: X\npreflight:\n---\nRead notes.md.\n",
                                      ['notes.md'])
          assert_empty s.preflight
          s = SkillSpec.from_markdown('x', '/s/x', :user, "---\ndescription: X\n---\nRead notes.md.\n",
                                      %w[notes.md other.md])
          assert_equal ['notes.md'], s.preflight
        end

        def test_frontmatter_forms
          text = "---\nname: pdf\ndescription: \"Fill PDFs\"\nallowed-tools: read grep\nlicense: MIT\n" \
                 "aliases:\n  - forms\n  - acroform\n---\n\nBody\n"
          s = SkillSpec.from_markdown('pdf', '/s/pdf', :project, text)
          assert_equal 'Fill PDFs', s.description
          assert_equal %w[read grep], s.allowed_tools
          assert_equal %w[forms acroform], s.aliases
          assert_equal "Body\n", s.body
          err = assert_raises(SkillLoadError) do
            SkillSpec.from_markdown('x', '/x', :user, "---\ndescription: X\naliases: [1]\n---\n")
          end
          assert_includes err.message, '`aliases` must be a list of strings'
        end

        def test_names_file_matches_whole_paths_only
          assert Skills.names_file?('See references/api.md.', 'references/api.md')
          assert Skills.names_file?('`references/api.md`', 'references/api.md')
          assert Skills.names_file?('skills/x/references/api.md', 'references/api.md')
          refute Skills.names_file?('see data.md', 'a.md')
          refute Skills.names_file?('references/api.md.bak', 'references/api.md.b')
          refute Skills.names_file?('references/api.mdx', 'references/api.md')
        end

        def test_preamble_falls_back_to_the_absolute_path
          s = spec('x', 'X', 'Body.').with_root('/elsewhere/x', :builtin).with_side_files(['a.md'])
          assert_equal "Skill folder: /elsewhere/x. Paths in this skill are relative to it.\n" \
                       "Known side files: a.md\n\nBody.", s.lowered('/repo')
          s = s.with_root('/repo/skills/x', :project)
          assert s.lowered('/repo').start_with?('Skill folder: skills/x (absolute: /repo/skills/x).')
          refute s.lowered('/rep').start_with?('Skill folder: o/'), 'whole path components only'
          assert_equal 'Plain.', spec('y', 'Y', 'Plain.').lowered
        end

        def test_dangling_and_unknown_ids_are_errors
          set = SkillSet.new.with_skill(spec('a', 'A', 'a')).with_alias('old', 'gone')
          err = assert_raises(SkillError) { set.resolve('old') }
          assert_equal :dangling_alias, err.reason
          assert_equal 'skill alias "old" points at "gone", which is not a skill', err.message
          err = assert_raises(SkillError) { set.resolve('zzz') }
          assert_equal 'no skill "zzz"; valid ids: a', err.message
        end

        def test_the_index_and_inline_forms_come_from_the_same_set
          set = SkillSet.new.with_skill(spec('deck', 'Slide decks', 'Use 16:9.')).with_alias('slides', 'deck')
          index = set.lower(RunProfile.with_tools)
          assert_equal 1, index.length
          assert_equal :catalog_index, index[0].kind
          assert_equal 'skills', index[0].label
          assert_equal ProfilePredicate.tools, index[0].requires
          assert_equal "Catalog \"skills\":\n- deck: Slide decks\nBefore following a skill, call `load_skill` " \
                       'with its id to read it in full. Do not work from the description alone.',
                       index[0].rendered
          inline = set.lower(RunProfile.text_only)[0]
          assert_equal ProfilePredicate.no_tools, inline.requires
          assert_equal "Catalog \"skills\", every entry in full:\n\n## deck: Slide decks\n\nUse 16:9.", inline.rendered
          assert_empty SkillSet.new.lower(RunProfile.with_tools)

          s = set.get('deck').to_section
          assert_equal [:skill, 'deck'], [s.kind, s.label]
        end

        def test_the_index_lowers_into_a_prompt_plan_for_the_run
          set = SkillSet.new.with_skill(spec('deck', 'Slide decks', 'Use 16:9.'))
          plan = PromptPlan.new(sections: [PromptSection.text(:base, 'Base.'), *set.lower(RunProfile.with_tools),
                                           *set.lower(RunProfile.text_only)])
          assert_includes plan.prepare(RunProfile.with_tools).render, '- deck: Slide decks'
          refute_includes plan.prepare(RunProfile.with_tools).render, '16:9'
          assert_includes plan.prepare(RunProfile.text_only).render, 'Use 16:9.'
        end

        def test_inline_form_respects_the_cap
          big = 'x' * (Skills::INLINE_CAP_BYTES - 100)
          set = SkillSet.new.with_skill(spec('a', 'A', big)).with_skill(spec('b', 'B', 'b' * 200))
                        .with_skill(spec('c', 'C', 'c'))
          text = set.inline_text
          assert_includes text, big
          assert text.end_with?("\n\n(2 more entries left out to stay under #{Skills::INLINE_CAP_BYTES} bytes: b, c.)")
        end

        def test_only_keeps_named_skills_through_aliases
          set = SkillSet.new.with_skill(spec('deck', 'D', 'd')).with_skill(spec('pdf', 'P', 'p'))
                        .with_alias('slides', 'deck')
          only = set.only(:slides)
          assert_equal ['deck'], only.ids
          assert_equal({ 'slides' => 'deck' }, only.aliases)
          assert_raises(SkillError) { set.only('nope') }
        end

        def test_standard_roots
          reg = SkillRegistry.standard(project_dir: '/repo/.cosmos', user_dir: '/home/me/.config/cosmos')
          got = reg.roots.map { |r| [r.path, r.origin] }
          assert_equal [['/repo/.cosmos/skills', :project], ['/home/me/.config/cosmos/skills', :user]], got
          assert_empty roots.load.set.ids, 'missing roots are skipped'
        end
      end
    end
  end
end
