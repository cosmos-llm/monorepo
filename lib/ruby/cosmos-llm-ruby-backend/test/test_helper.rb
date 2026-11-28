# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'cosmos/llm/backend'

require 'fileutils'
require 'tmpdir'
require 'minitest/autorun'

# Paths into the Rust crate, which owns the data files, golden files and
# fixtures.
module RustCrate
  # @param rel [String] a path relative to the crate root
  # @return [String]
  def self.path(rel) = File.join(Cosmos::Llm::Backend::RUST_CRATE_DIR, rel)

  # @param rel [String]
  # @return [Object] the parsed JSON file
  def self.json(rel) = JSON.parse(File.read(path(rel), encoding: Encoding::UTF_8))
end

# Fake CLIs: small shell scripts in a temporary directory, so no real agent
# needs to be installed and nothing calls a model.
module FakeCli
  B = Cosmos::Llm::Backend

  def setup
    super
    @dir = Dir.mktmpdir('cosmos-backend')
  end

  def teardown
    FileUtils.rm_rf(@dir)
    super
  end

  # Writes an executable +#!/bin/sh+ script.
  #
  # @return [String] its path
  def write_script(name, body)
    path = File.join(@dir, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
    path
  end

  # A spec from its serde shape, checked to validate.
  def spec(hash)
    s = B::BackendSpec.from_h(hash)
    assert_empty s.validate
    s
  end

  def detector(**) = B::Detector.new(search_path: @dir, probe_timeout: 5, **)

  def turn(prompt = 'hi', **) = B::Turn.new(prompt: prompt, cwd: @dir, **)
end
