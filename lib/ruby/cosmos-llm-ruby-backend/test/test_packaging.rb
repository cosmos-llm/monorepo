# frozen_string_literal: true

require_relative 'test_helper'
require 'minitest/mock'
require 'rake'
require 'rubygems'

# The packaged gem must carry its own copy of the Rust crate's data files,
# or the built-in registry cannot load outside the repository.
class TestPackaging < Minitest::Test
  DataFiles = Cosmos::Llm::Backend::DataFiles
  ROOT = DataFiles::GEM_ROOT

  def gemspec
    @gemspec ||= Dir.chdir(ROOT) { Gem::Specification.load(File.join(ROOT, 'cosmos-llm-backend.gemspec')) }
  end

  def test_gemspec_ships_every_data_file
    missing = DataFiles.gem_files - gemspec.files
    assert_empty missing, "the gem would ship without #{missing.join(', ')}"
    assert_equal %w[data/backends.json data/tool_names.json], DataFiles.gem_files
  end

  def test_every_data_file_has_a_canonical_copy
    DataFiles::NAMES.each do |name|
      assert File.file?(DataFiles.canonical_path(name)), "missing #{DataFiles.canonical_path(name)}"
    end
  end

  def test_build_copies_the_data_files_first
    previous = Rake.application
    Rake.application = Rake::Application.new
    Dir.chdir(ROOT) { Rake.load_rakefile(File.join(ROOT, 'Rakefile')) }
    assert_includes Rake::Task['build'].prerequisites, 'data:sync'
  ensure
    Rake.application = previous
  end

  def test_copies_are_git_ignored
    skip 'not a git checkout' unless git('rev-parse', '--git-dir')

    DataFiles.gem_files.each { |file| assert git('check-ignore', '-q', file), "#{file} is not git-ignored" }
  end

  def test_path_prefers_the_canonical_file
    name = 'backends.json'
    assert_equal DataFiles.canonical_path(name), DataFiles.path(name)
    DataFiles.stub(:canonical_path, File.join(ROOT, 'no-such-file.json')) do
      assert_equal DataFiles.bundled_path(name), DataFiles.path(name)
    end
  end

  private

  def git(*)
    system('git', *, chdir: ROOT, out: File::NULL, err: File::NULL)
  end
end
