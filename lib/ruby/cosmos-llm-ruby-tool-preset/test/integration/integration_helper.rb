# frozen_string_literal: true

# Runs the presets against the real cosmos-llm-tool gem, in a process of its
# own: the unit tests under test/cosmos replace Cosmos::Llm::Tool.define with
# a mock, so they cannot run alongside these.

$LOAD_PATH.unshift File.expand_path('../../lib', __dir__)

require 'json'
require 'minitest/autorun'
require 'cosmos/llm/tool'
require 'cosmos/llm/virtual_filesystem'
require 'cosmos/llm/tool/preset'

module PresetIntegration
  # Helpers shared by the integration tests.
  module Helpers
    Preset = Cosmos::Llm::Tool::Preset
    VFS = Cosmos::Llm::VirtualFilesystem

    def build_fs
      VFS::Filesystem.new('project') do
        file 'README.md', content: "# Demo\n"
        directory 'src' do
          file 'main.rb', content: "def greet\n  puts 'hi'\nend\n"
          file 'util.rb', content: "x = 1\nx = 1\n"
        end
      end
    end

    # The tool's Outcome for +input+, with its JSON content parsed.
    def run_tool(tool, input)
      outcome = tool.call_outcome(input)
      [outcome, JSON.parse(outcome.text)]
    end
  end
end
