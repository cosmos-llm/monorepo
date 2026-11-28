# frozen_string_literal: true

require_relative 'integration_helper'
require 'cosmos/llm/test_helper'
require 'cosmos/llm/context'

module PresetIntegration
  # catalog_fetch and Preset.with_catalogs (1103), ported from the Rust
  # tests in cosmos-llm-tool/src/preset/catalog.rs.
  class CatalogFetchTest < Minitest::Test
    include Helpers
    include Cosmos::Llm::TestHelper

    Context = Cosmos::Llm::Context

    def catalogs
      [Context::Catalog.new(name: 'systems')
                       .with_entry(Context::CatalogEntry.new(id: 'dusk', label: 'Muted purples',
                                                             body: Context::BodyRef.vfs('systems/dusk.md')))
                       .with_entry(Context::CatalogEntry.new(id: 'neon', label: 'High contrast',
                                                             body: Context::BodyRef.inline('Neon.'))),
       Context::Catalog.new(name: 'fonts')
                       .with_entry(Context::CatalogEntry.new(id: 'serif', label: 'Book faces',
                                                             body: Context::BodyRef.vfs('fonts/serif.md')))]
    end

    def fs
      VFS::Filesystem.new('/') do
        directory('systems') { file 'dusk.md', content: 'Dusk: #2b2d42.' }
        file 'secret.txt', content: 'hunter2'
      end
    end

    # Counts every read, to prove a rejected call touches nothing.
    class Counting
      attr_reader :reads

      def initialize
        @reads = 0
      end

      def read_body(_ref)
        @reads += 1
        'read'
      end
    end

    def test_fetches_through_the_entry_ref
      tool = Preset.catalog_fetch(catalogs, bodies: fs)
      outcome, body = run_tool(tool, catalog: 'systems', id: 'dusk')
      refute outcome.is_error
      assert_equal({ 'catalog' => 'systems', 'id' => 'dusk', 'label' => 'Muted purples',
                     'content' => 'Dusk: #2b2d42.' }, body)
      assert_equal :catalog_fetch, tool.name
      assert_equal :read_only, tool.spec.effect
      assert_includes tool.description, 'Catalogs: systems, fonts.'
    end

    def test_unknown_id_lists_valid_ids_and_reads_nothing
      source = Counting.new
      tool = Preset.catalog_fetch(catalogs, bodies: source)
      ['secret.txt', '../secret.txt', '/secret.txt', 'missing'].each do |id|
        outcome, body = run_tool(tool, catalog: 'systems', id: id)
        assert outcome.is_error, id
        assert_equal "catalog \"systems\" has no entry #{id.inspect}; valid ids: dusk, neon", body['error']
      end
      assert_equal 0, source.reads
    end

    def test_a_path_id_never_reaches_the_filesystem
      _, body = run_tool(Preset.catalog_fetch(catalogs, bodies: fs), catalog: 'systems', id: 'secret.txt')
      refute_includes body.to_s, 'hunter2'
    end

    def test_catalog_name_is_checked_and_needed_when_ambiguous
      tool = Preset.catalog_fetch(catalogs, bodies: fs)
      outcome, body = run_tool(tool, catalog: 'x', id: 'dusk')
      assert outcome.is_error
      assert_equal 'no catalog "x"; valid catalogs: systems, fonts', body['error']
      _, body = run_tool(tool, id: 'dusk')
      assert_equal 'catalog is required; valid catalogs: systems, fonts', body['error']
    end

    def test_a_listed_entry_whose_body_is_missing_is_an_error
      outcome, body = run_tool(Preset.catalog_fetch(catalogs, bodies: fs), catalog: 'fonts', id: 'serif')
      assert outcome.is_error
      assert_equal 'catalog "fonts": the body of "serif" could not be read', body['error']
    end

    def test_tools_profile_gets_an_index
      index = catalogs.first.lower(Context::RunProfile.with_tools, fs).sections[0].rendered
      assert_includes index, '- dusk: Muted purples'
      assert_includes index, '`catalog_fetch`'
      refute_includes index, '#2b2d42'
    end

    def test_catalog_may_be_omitted_when_there_is_one
      _, body = run_tool(Preset.catalog_fetch(catalogs.first, bodies: fs), id: 'neon')
      assert_equal 'Neon.', body['content']
    end

    def test_text_profile_gets_bodies_inline
      inline = catalogs.first.lower(Context::RunProfile.text_only, fs).sections[0].rendered
      assert_includes inline, 'Dusk: #2b2d42.'
      refute_includes inline, 'catalog_fetch'
    end

    def catalog_chat
      chat = Cosmos::Llm::Chat.new(provider: :openai, model: 'gpt-4o', api_key: 'sk-test')
      Preset.with_catalogs(chat.with_instructions('Be terse.'), catalogs, bodies: fs)
    end

    def test_with_catalogs_puts_the_index_in_every_request
      script = stub_replies tool_call(:catalog_fetch, { catalog: 'systems', id: 'dusk' }), 'Done.'
      catalog_chat.ask('Use dusk.')

      head = "Be terse.\n\nCatalog \"systems\":\n- dusk: Muted purples\n"
      firsts = script.requests.map { |r| r.messages.first.text }
      assert_equal 2, firsts.length
      assert(firsts.all? { |t| t.start_with?(head) })
      assert_includes firsts.first, 'Catalog "fonts":'
    end

    def test_with_catalogs_runs_catalog_fetch_in_the_chat
      stub_replies tool_call(:catalog_fetch, { catalog: 'systems', id: 'dusk' }), 'Done.'
      chat = catalog_chat
      chat.ask('Use dusk.')
      assert_includes chat.messages[2].text, 'Dusk: #2b2d42.', 'the tool result'
      assert_equal(['catalog_fetch'], chat.tools.map { |t| t['name'] })
    end

    def test_with_only_empty_catalogs_the_index_is_removed
      chat = Preset.with_catalogs(catalog_chat, [Context::Catalog.new(name: 'empty')])
      assert_equal 'Be terse.', chat.system_prompt
    end
  end
end
