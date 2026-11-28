# frozen_string_literal: true

require_relative 'integration_helper'

module PresetIntegration
  class ReadBeforeWriteTest < Minitest::Test
    include Helpers

    def setup
      @ws = Preset.workspace(build_fs)
      @read = Preset.read(@ws)
      @edit = Preset.edit(@ws)
      @write = Preset.write(@ws)
    end

    def test_effects
      assert_equal :read_only, @read.call_effect
      assert_equal :mutating, @edit.call_effect
      assert_equal :mutating, @write.call_effect
      assert_equal :read_only, Preset.write(@ws, dry_run: true).call_effect
      assert_equal :read_only, Preset.grep(@ws).spec.effect
    end

    def test_editing_an_unread_file_is_refused_then_allowed_after_a_read
      outcome, body = run_tool(@edit, file_path: 'src/main.rb', old_string: "'hi'", new_string: "'hello'")

      assert outcome.is_error
      assert_match(/has not been read yet/, body['error'])

      @read.call_outcome(file_path: 'src/main.rb')
      outcome, body = run_tool(@edit, file_path: 'src/main.rb', old_string: "'hi'", new_string: "'hello'")

      refute outcome.is_error
      assert_equal 1, body['replacements']
      assert_includes @ws.store.read('src/main.rb'), "puts 'hello'"
    end

    def test_an_outside_write_makes_the_next_edit_stale
      @read.call_outcome(file_path: 'src/main.rb')
      run_tool(@edit, file_path: 'src/main.rb', old_string: "'hi'", new_string: "'hello'")
      # Our own edit refreshed the stamp, so a second edit is fine...
      outcome, = run_tool(@edit, file_path: 'src/main.rb', old_string: 'greet', new_string: 'welcome')
      refute outcome.is_error

      # ...but a change made behind the tools' back is not
      @ws.store.write('src/main.rb', "def other; end\n")
      outcome, body = run_tool(@edit, file_path: 'src/main.rb', old_string: 'other', new_string: 'x')

      assert outcome.is_error
      assert_match(/changed since you last read it/, body['error'])
      assert_equal "def other; end\n", @ws.store.read('src/main.rb')
    end

    def test_write_needs_no_read_for_a_new_file
      outcome, body = run_tool(@write, file_path: 'src/new.rb', content: "new\n")

      refute outcome.is_error
      assert body['created']
    end

    def test_write_needs_a_read_for_an_existing_file
      outcome, body = run_tool(@write, file_path: 'README.md', content: "# Replaced\n")
      assert outcome.is_error
      assert_match(/README.md has not been read yet/, body['error'])

      @read.call_outcome(file_path: 'README.md')
      _, body = run_tool(@write, file_path: 'README.md', content: "# Replaced\n")
      assert body['updated']
      assert_equal "# Replaced\n", @ws.store.read('README.md')
    end

    def test_write_then_edit_does_not_trip_the_guard
      run_tool(@write, file_path: 'notes.txt', content: "one\n")
      outcome, = run_tool(@edit, file_path: 'notes.txt', old_string: 'one', new_string: 'two')

      refute outcome.is_error
      assert_equal "two\n", @ws.store.read('notes.txt')
    end

    def test_dry_run_write_changes_nothing
      outcome, body = run_tool(Preset.write(@ws, dry_run: true), file_path: 'README.md', content: 'x')

      refute outcome.is_error
      assert body['dry_run']
      assert_equal 'x', body['content']
      assert_equal "# Demo\n", @ws.store.read('README.md')
    end

    def test_tools_built_from_the_same_filesystem_share_a_workspace
      fs = build_fs
      Preset.read(fs).call_outcome(file_path: 'README.md')
      outcome, = run_tool(Preset.write(fs), file_path: 'README.md', content: "# Shared\n")

      refute outcome.is_error
      assert_equal "# Shared\n", Preset::Workspace.for(fs).filesystem.find_file('README.md').content
      assert_equal "# Demo\n", fs.find_file('README.md').content
    end
  end
end
