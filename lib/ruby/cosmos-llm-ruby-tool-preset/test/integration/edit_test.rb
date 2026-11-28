# frozen_string_literal: true

require_relative 'integration_helper'

module PresetIntegration
  class EditTest < Minitest::Test
    include Helpers

    def setup
      @ws = Preset.workspace(build_fs)
      @edit = Preset.edit(@ws)
      read = Preset.read(@ws)
      %w[README.md src/main.rb src/util.rb].each { |path| read.call_outcome(file_path: path) }
    end

    def edit(input)
      run_tool(@edit, input)
    end

    def test_multiple_matches_need_replace_all
      outcome, body = edit(file_path: 'src/util.rb', old_string: 'x = 1', new_string: 'x = 2')
      assert outcome.is_error
      assert_match(/occurs 2 times/, body['error'])

      outcome, body = edit(file_path: 'src/util.rb', old_string: 'x = 1', new_string: 'x = 2', replace_all: true)
      refute outcome.is_error
      assert_equal 2, body['replacements']
      assert_equal "x = 2\nx = 2\n", @ws.store.read('src/util.rb')
    end

    def test_no_match_explains_itself
      _, body = edit(file_path: 'src/main.rb', old_string: "def greet\n    puts 'hi'", new_string: 'x')
      assert_match(/matches if whitespace is ignored/, body['error'])

      _, body = edit(file_path: 'src/main.rb', old_string: "1\tdef greet", new_string: 'x')
      assert_match(/line-number prefixes/, body['error'])
    end

    def contents
      @ws.store.list.to_h { |path| [path, @ws.store.read(path)] }
    end

    def test_multi_edit_with_a_missing_span_leaves_every_file_unchanged
      before = contents
      outcome, body = edit(edits: [
                             { 'file_path' => 'src/main.rb', 'old_string' => 'greet', 'new_string' => 'welcome' },
                             { 'file_path' => 'README.md', 'old_string' => 'Demo', 'new_string' => 'Example' },
                             { 'file_path' => 'src/util.rb', 'old_string' => 'missing', 'new_string' => 'y' }
                           ])

      assert outcome.is_error
      assert_match(%r{\Aedit 3 in src/util.rb: old_string was not found}, body['error'])
      assert_equal before, contents
    end

    def test_multi_edit_applies_in_order_across_files
      outcome, body = edit(file_path: 'src/main.rb', edits: [
                             { 'old_string' => 'greet', 'new_string' => 'welcome' },
                             { 'old_string' => 'def welcome', 'new_string' => 'def welcome(name)' },
                             { 'file_path' => 'README.md', 'old_string' => 'Demo', 'new_string' => 'Example' }
                           ])

      refute outcome.is_error, body['error']
      assert_equal 2, body['files'].size
      assert_match(/\Adef welcome\(name\)\n/, @ws.store.read('src/main.rb'))
      assert_equal "# Example\n", @ws.store.read('README.md')
    end

    def test_empty_old_string_creates_a_file
      outcome, body = edit(file_path: 'docs/new.md', old_string: '', new_string: "hello\n")

      refute outcome.is_error
      assert body['created']
      assert_equal "hello\n", @ws.store.read('docs/new.md')

      outcome, = edit(file_path: 'README.md', old_string: '', new_string: 'x')
      assert outcome.is_error
    end

    def test_crlf_files_stay_crlf
      @ws.store.write('win.txt', "one\r\ntwo\r\n")
      Preset.read(@ws).call_outcome(file_path: 'win.txt')
      outcome, = edit(file_path: 'win.txt', old_string: "one\ntwo", new_string: "uno\ndos")

      refute outcome.is_error
      assert_equal "uno\r\ndos\r\n", @ws.store.read('win.txt')
    end

    def test_bad_arguments
      _, body = edit(file_path: 'src/main.rb', old_string: 'greet', new_string: 'greet')
      assert_match(/are the same/, body['error'])

      _, body = edit(old_string: 'a', new_string: 'b')
      assert_match(/file_path is required/, body['error'])

      _, body = edit(file_path: 'nope.rb', old_string: 'a', new_string: 'b')
      assert_match(/File not found/, body['error'])
    end

    def test_reports_line_counts
      _, body = edit(file_path: 'src/main.rb', old_string: "  puts 'hi'\n", new_string: "  puts 'a'\n  puts 'b'\n")

      assert_equal [2, 1], [body['lines_added'], body['lines_removed']]
      assert_equal 'Edited src/main.rb (+2 -1)', body['message']
    end
  end
end
