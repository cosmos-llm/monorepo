# frozen_string_literal: true

require_relative 'integration_helper'

module PresetIntegration
  class PathsTest < Minitest::Test
    include Helpers

    def paths(tool, input)
      _, body = run_tool(tool, input)
      body['paths'] || body['files']&.map { |f| f['path'] } || body['matches'].map { |m| m['file'] }.uniq
    end

    def test_glob_list_and_grep_agree_on_patterns
      ws = Preset.workspace(build_fs)
      { 'src/**/*.rb' => %w[src/main.rb src/util.rb], '*.rb' => %w[src/main.rb src/util.rb],
        'src/*.rb' => %w[src/main.rb src/util.rb], '**/*.md' => %w[README.md],
        'src/[m]*.rb' => %w[src/main.rb], '{README,LICENSE}.md' => %w[README.md] }.each do |pattern, expected|
        assert_equal expected, paths(Preset.glob(ws), pattern: pattern), "glob #{pattern}"
        assert_equal expected, paths(Preset.list(ws), pattern: pattern), "list #{pattern}"
        assert_equal expected, paths(Preset.grep(ws), pattern: '.', file_pattern: pattern), "grep #{pattern}"
      end
    end

    def test_listed_paths_are_the_paths_read_takes
      ws = Preset.workspace(build_fs)
      _, body = run_tool(Preset.list(ws), {})

      assert_equal(%w[README.md src/main.rb src/util.rb], body['files'].map { |f| f['path'] })
      body['files'].each { |f| refute Preset.read(ws).call_outcome(file_path: f['path']).is_error }
    end

    def test_older_presets_see_the_store_through_a_workspace
      ws = Preset.workspace(build_fs)
      ws.write_all('src/main.rb' => "changed\n")
      _, body = run_tool(Preset.diff(ws), path_a: 'src/main.rb', path_b: 'src/util.rb')

      assert body['success'], body['error']
    end

    def test_file_tools
      names = Preset.file_tools(build_fs).map(&:name)

      assert_equal %i[read write edit list glob grep], names
    end
  end

  class FileTrackerTest < Minitest::Test
    FileTracker = Cosmos::Llm::Tool::Preset::FileTracker

    def test_checks
      tracker = FileTracker.new
      assert_equal :unread, tracker.check('/a.rb', 'sha256:1')

      tracker.record('./a.rb', 'sha256:1')
      assert_nil tracker.check('a.rb', 'sha256:1')
      assert_equal :stale, tracker.check('a.rb', 'sha256:2')
    end

    def test_round_trip_and_forget
      copy = FileTracker.from_h(JSON.parse(JSON.generate(FileTracker.new('a.rb' => 'sha256:1').to_h)))

      assert_equal({ 'v' => 1, 'stamps' => { 'a.rb' => 'sha256:1' } }, copy.to_h)
      copy.forget('a.rb')
      assert_equal :unread, copy.check('a.rb', 'sha256:1')
    end
  end
end
