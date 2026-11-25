# frozen_string_literal: true

require_relative '../test_helper'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'

class TestExecutable < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)

  def test_gemspec_ships_the_cli
    spec = Gem::Specification.load(File.join(ROOT, 'cosmos-llm.gemspec'))

    assert_includes spec.executables, 'cllm'
    assert_includes spec.files, 'exe/cllm'
  end

  def test_cli_runs
    out, status = Open3.capture2e(RbConfig.ruby, '-I', File.join(ROOT, 'lib'),
                                  File.join(ROOT, 'exe', 'cllm'), 'help')

    assert status.success?, out
    assert_match(/prompt/, out)
  end
end
