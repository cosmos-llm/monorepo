# frozen_string_literal: true

require 'test_helper'
require 'json'

module Cosmos
  module Llm
    module Context
      # Catalogs (1103) against the Rust golden and the unit tests in
      # catalog.rs.
      class TestCatalog < Minitest::Test
        RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust-context/tests/golden', __dir__)

        def rust_golden(name) = JSON.parse(File.read(File.join(RUST_GOLDEN, "#{name}.json")))

        def catalog
          Catalog.new(name: 'design-systems')
                 .with_entry(CatalogEntry.new(id: 'dusk', label: 'Muted purples', body: BodyRef.vfs('systems/dusk.md')))
                 .with_entry(CatalogEntry.new(id: 'mono', label: 'Black and white', body: BodyRef.store('mono')))
                 .with_entry(CatalogEntry.new(id: 'neon', label: 'High contrast',
                                              body: BodyRef.inline('Neon: #39ff14 on #000.')))
        end

        def bodies
          fs = VirtualFilesystem::Filesystem.new('/') do
            directory('systems') { file 'dusk.md', content: 'Dusk: #2b2d42, #8d99ae.' }
          end
          [fs, { 'mono' => 'Mono: #000, #fff.' }]
        end

        # Counts reads, to show what touches the source.
        class Counting
          attr_reader :reads

          def initialize = @reads = 0

          def read_body(_ref)
            @reads += 1
            'x'
          end
        end

        def test_catalog_golden
          want = catalog.with_fetch_hint('Fetch a system before using its colors.').with_inline_cap(4096)
          golden = rust_golden('catalog')
          assert_equal want, Catalog.from_h(golden)
          assert_equal golden, want.to_h
          assert_equal want, Catalog.from_h(JSON.parse(want.to_json))

          index = want.lower(RunProfile.with_tools)
          assert_equal "Catalog \"design-systems\":\n- dusk: Muted purples\n- mono: Black and white\n" \
                       "- neon: High contrast\nFetch a system before using its colors.", index.sections[0].rendered
          plan = PromptPlan.new.with_section(PromptSection.text(:base, 'Base.')).with_section(index.sections[0])
          assert_equal :session, plan.prepare(RunProfile.with_tools).sections[1].stability
          assert_equal 1, plan.prepare(RunProfile.text_only).sections.length
        end

        def test_tools_profile_gets_an_index_and_reads_nothing
          source = Counting.new
          out = catalog.lower(RunProfile.with_tools, source)
          assert_equal 0, source.reads
          assert_empty out.omitted
          s = out.sections[0]
          assert_equal [:catalog_index, 'design-systems', ProfilePredicate.tools], [s.kind, s.label, s.requires]
          assert_equal "Catalog \"design-systems\":\n- dusk: Muted purples\n- mono: Black and white\n" \
                       "- neon: High contrast\nBefore using an entry, call `catalog_fetch` with catalog " \
                       '"design-systems" and its id to read it in full. Do not work from the label alone.',
                       s.rendered
        end

        def full_inline
          "Catalog \"design-systems\", every entry in full:\n\n" \
            "## dusk: Muted purples\n\nDusk: #2b2d42, #8d99ae.\n\n" \
            "## mono: Black and white\n\nMono: #000, #fff.\n\n" \
            "## neon: High contrast\n\nNeon: #39ff14 on #000."
        end

        def test_tool_less_profile_gets_bodies_inline
          out = catalog.lower(RunProfile.text_only, bodies)
          assert_equal ProfilePredicate.no_tools, out.sections[0].requires
          assert_equal full_inline, out.sections[0].rendered
          assert_empty out.omitted
        end

        def test_inline_respects_the_cap_and_reports_omissions
          cap = full_inline.index("\n\n## mono")
          out = catalog.with_inline_cap(cap).lower(RunProfile.text_only, bodies)
          assert_equal %w[mono neon], out.omitted
          text = out.sections[0].rendered
          assert text.start_with?(full_inline[0, cap])
          assert text.end_with?("\n\n(2 more entries left out to stay under #{cap} bytes: mono, neon.)")
          refute_includes text, 'Mono:'
        end

        def test_unknown_id_lists_valid_ids_and_reads_nothing
          source = Counting.new
          err = assert_raises(CatalogError) { catalog.fetch('../etc/passwd', source) }
          assert_equal 0, source.reads
          assert_equal :unknown_entry, err.reason
          assert_equal 'catalog "design-systems" has no entry "../etc/passwd"; valid ids: dusk, mono, neon',
                       err.message
          assert_equal 'Mono: #000, #fff.', catalog.fetch('mono', bodies)
          assert_equal 'Dusk: #2b2d42, #8d99ae.', catalog.fetch('dusk', bodies)
        end

        def test_missing_body_is_an_error
          err = assert_raises(CatalogError) { catalog.fetch('dusk') }
          assert_equal :missing_body, err.reason
          assert_equal 'catalog "design-systems": the body of "dusk" could not be read', err.message
          assert_raises(CatalogError) { catalog.lower(RunProfile.text_only) }
        end

        def test_empty_catalog_lowers_to_nothing
          assert_empty Catalog.new(name: 'x').lower(RunProfile.with_tools).sections
        end

        def test_body_sources
          assert_equal 'p', BodySources.coerce(:key.to_proc).read_body(BodyRef.store('p'))
          assert_equal 'v', BodySources.coerce({ k: 'v' }).read_body(BodyRef.store('k'))
          assert_nil BodySources.coerce({ 'k' => 'v' }).read_body(BodyRef.vfs('k'))
          assert_raises(ArgumentError) { BodySources.coerce(42) }
          assert_raises(ArgumentError) { BodyRef.from_h('type' => 'url', 'url' => 'x') }
        end
      end
    end
  end
end
