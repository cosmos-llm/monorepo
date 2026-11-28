# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require_relative 'integration_helper'

module PresetIntegration
  class SpillTest < Minitest::Test
    include Helpers

    def big_fs
      lines = Array.new(200) { |i| "needle #{i} #{'x' * 200}\n" }.join
      VFS::Filesystem.new('/') { file 'big.txt', content: lines }
    end

    def test_a_large_grep_result_spills
      ws = Preset.workspace(big_fs)
      outcome, body = run_tool(Preset.grep(ws), pattern: 'needle')

      refute outcome.is_error
      assert body['spilled']
      assert_match(%r{\Aresults/grep-\h{12}\.json\z}, body['path'])
      assert_equal Preset::Workspace::DEFAULT_PREVIEW_CHARS, body['preview'].length
      assert_operator outcome.text.length, :<, 5_000
    end

    def test_the_unspilled_grep_result_is_over_50_kb
      assert_operator JSON.generate(Preset::Grep.run(Preset.workspace(big_fs), 'needle', nil)).length, :>, 50_000
    end

    def test_read_returns_a_spilled_result_in_full
      ws = Preset.workspace(big_fs)
      full = JSON.generate(Preset::Grep.run(ws, 'needle', nil))
      _, body = run_tool(Preset.grep(ws), pattern: 'needle')
      _, page = run_tool(Preset.read(ws), file_path: body['path'])

      refute page['truncated']
      assert_equal JSON.parse(full), JSON.parse(page['content'].gsub(/^ *\d+\t/, ''))
    end

    def test_spilled_results_are_hidden_from_listings_unless_asked_for
      ws = Preset.workspace(big_fs)
      Preset.grep(ws).call_outcome(pattern: 'needle')

      assert_equal(['big.txt'], ws.entries.map { |entry| entry[:path] })
      _, body = run_tool(Preset.glob(ws), pattern: 'results/*.json')
      assert_equal 1, body['count']
    end

    def test_small_results_and_errors_are_inline
      ws = Preset.workspace(big_fs)
      _, body = run_tool(Preset.grep(ws), pattern: 'needle 7 ')
      refute body.key?('spilled')

      _, body = run_tool(Preset.grep(ws), pattern: '[')
      refute body.key?('spilled')
    end

    def test_a_directory_store_spills_into_memory
      Dir.mktmpdir do |dir|
        store = VFS::Store::Directory.new(dir)
        store.write('big.txt', big_fs.find_file('big.txt').content)
        ws = Preset.workspace(store)
        _, body = run_tool(Preset.grep(ws), pattern: 'needle')

        assert_equal ['big.txt'], Dir.children(dir)
        refute Preset.read(ws).call_outcome(file_path: body['path']).is_error
      end
    end

    def test_read_pages_large_files
      ws = Preset.workspace(big_fs, page_chars: 1_000)
      _, body = run_tool(Preset.read(ws), file_path: 'big.txt')

      assert body['truncated']
      assert_equal 4, body['read_lines']
      assert_equal 4, body['next_offset']
      _, body = run_tool(Preset.read(ws), file_path: 'big.txt', offset: 198)
      assert_equal 2, body['read_lines']
      refute body['truncated']
    end
  end
end
