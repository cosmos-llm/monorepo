# frozen_string_literal: true

require_relative 'sandbox_helper'

module PresetIntegration
  # exec and run_code under the real backends. Each test is skipped when its
  # runtime (bwrap, runsc) is missing or cannot start a sandbox on this host.
  module RealSandboxTests
    Policy = Cosmos::Llm::Tool::Preset::SandboxPolicy
    Sandbox = Cosmos::Llm::Tool::Preset::Sandbox

    def setup
      skip "#{backend.name} is not usable on this host" unless RealSandbox.usable?(backend)
      @workspace = Helpers::Preset.workspace(build_fs)
    end

    def exec(**options)
      Helpers::Preset.exec(@workspace, backend: backend, **options)
    end

    def host_program(name)
      path = Sandbox.which(name)
      path && File.realpath(path)
    end

    def test_a_command_runs_and_its_changes_come_back
      _, body = run_tool(exec, command: 'cat src/main.rb && echo made > made.txt')

      assert body['success'], body.inspect
      assert_includes body['stdout'], 'def greet'
      assert_equal "made\n", @workspace.find('made.txt').content
    end

    def test_no_network_blocks_curl_and_the_run_reports_it
      curl = host_program('curl')
      skip 'curl is not installed' unless curl
      _, body = run_tool(exec, command: "#{curl} -sS --max-time 5 https://example.com")

      refute body['success']
      assert body['network_blocked'], body.inspect
    end

    def test_a_read_only_policy_cannot_write
      _, body = run_tool(exec(sandbox: Policy.read_only), command: 'echo x > new.txt')

      refute body['success']
      assert_nil @workspace.find('new.txt')
    end

    def test_the_host_filesystem_is_not_visible
      _, body = run_tool(exec, command: "ls #{Dir.home} 2>&1; cat /etc/passwd 2>&1; echo done")

      assert_includes body['stdout'], 'done'
      refute_includes body['stdout'], 'root:x:0'
    end

    def test_run_code_runs_a_shell_snippet
      tool = Helpers::Preset.run_code(languages: %i[shell], backend: backend, interpreters: { shell: '/bin/sh' })
      _, body = run_tool(tool, language: 'shell', code: "echo hi; echo data > out.txt\n")

      assert_equal "hi\n", body['stdout']
      assert_equal [{ 'path' => 'out.txt', 'size' => 5, 'content' => "data\n" }], body['files']
    end
  end

  # Under bwrap.
  class BubblewrapSandboxTest < Minitest::Test
    include Helpers
    include RealSandboxTests

    def backend
      Sandbox::Bubblewrap.new
    end
  end

  # Under runsc.
  class GvisorSandboxTest < Minitest::Test
    include Helpers
    include RealSandboxTests

    def backend
      Sandbox::Gvisor.new
    end
  end
end
