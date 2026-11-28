# frozen_string_literal: true

require_relative 'integration_helper'
require 'tmpdir'
require 'fileutils'

module PresetIntegration
  # A sandbox backend that runs nothing: a script stands in for the command.
  # It gets +(argv, policy, dir)+, may write files into +dir+, and returns
  # +[stdout, stderr, exit_code]+. It checks support as a real backend does.
  class FakeSandbox
    Sandbox = Cosmos::Llm::Tool::Preset::Sandbox

    attr_reader :runs
    attr_accessor :supported

    def initialize(supported: true, &script)
      @supported = supported
      @script = script || ->(*) { ['', '', 0] }
      @runs = []
    end

    def name
      'fake'
    end

    def supported?
      @supported
    end

    def unsupported_reason(policy)
      policy.network.type == :allow ? 'the fake backend has no egress proxy' : nil
    end

    def run(argv, policy:, dir:, mounts: [], timeout_ms: nil, on_line: nil) # rubocop:disable Metrics/ParameterLists
      Sandbox.verify!(self, policy)
      @runs << { argv: argv, policy: policy, dir: dir, mounts: mounts, timeout_ms: timeout_ms,
                 files: Dir.glob('**/*', base: dir).sort }
      out, err, code = @script.call(argv, policy, dir)
      out.to_s.each_line { |line| on_line&.call(:stdout, line) }
      Sandbox::Result.new(exit_code: code || 0, stdout: out.to_s, stderr: err.to_s)
    end
  end

  # Whether a real backend works on this host (the runtime is installed
  # and can start a sandbox here).
  module RealSandbox
    module_function

    def usable?(backend)
      return false unless backend.supported?

      policy = Cosmos::Llm::Tool::Preset::SandboxPolicy.isolated(timeout_ms: 20_000)
      Dir.mktmpdir { |dir| backend.run(%w[/bin/sh -c true], policy: policy, dir: dir).success? }
    rescue StandardError
      false
    end
  end
end
