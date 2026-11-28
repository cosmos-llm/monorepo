# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'cosmos/llm/memory'

require 'fileutils'
require 'tmpdir'
require 'minitest/autorun'

# Paths into the Rust crate, which owns the golden files and fixtures.
module RustCrate
  # @param rel [String] a path relative to the crate root
  # @return [String]
  def self.path(rel) = File.join(Cosmos::Llm::Memory::RUST_CRATE_DIR, rel)

  # @param rel [String]
  # @return [Object] the parsed JSON file
  def self.json(rel) = JSON.parse(File.read(path(rel), encoding: Encoding::UTF_8))

  # @param rel [String]
  # @return [String]
  def self.read(rel) = File.read(path(rel), encoding: Encoding::UTF_8)

  # The Claude Code memory folder fixture.
  CLAUDE_CODE = 'tests/fixtures/claude_code'
end
