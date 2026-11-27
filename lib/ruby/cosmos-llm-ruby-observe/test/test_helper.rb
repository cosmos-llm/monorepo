# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'cosmos/llm/observe'

require 'minitest/autorun'

# Paths into the Rust crate, which owns the shared rules, fixtures and
# golden files.
module RustCrate
  # @param rel [String] a path relative to the crate root
  # @return [Hash] the parsed JSON file
  def self.json(rel)
    JSON.parse(File.read(File.join(Cosmos::Llm::Observe::RUST_CRATE_DIR, rel), encoding: Encoding::UTF_8))
  end
end
