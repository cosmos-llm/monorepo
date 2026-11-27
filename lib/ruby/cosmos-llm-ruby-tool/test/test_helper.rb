# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'json'
require 'cosmos/llm/tool'
require 'cosmos/llm/tool/schemas'

require 'minitest/autorun'

# Paths into the Rust crates, which own the shared fixtures and golden files.
module RustCrate
  RUST_DIR = File.expand_path('../../../rust', __dir__)

  CRATES = {
    tool: 'cosmos-llm-rust-tool',
    coding_tools: 'cosmos-llm-coding-tools'
  }.freeze

  # @param crate [Symbol] a key of {CRATES}
  # @param rel [String] a path relative to the crate root
  # @return [Object] the parsed JSON file
  def self.json(crate, rel)
    JSON.parse(File.read(File.join(RUST_DIR, CRATES.fetch(crate), rel), encoding: Encoding::UTF_8))
  end
end
