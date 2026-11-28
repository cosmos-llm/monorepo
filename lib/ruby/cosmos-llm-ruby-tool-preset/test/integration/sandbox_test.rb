# frozen_string_literal: true

# Assertion-heavy tests: the method and class size cops are off here.
# rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/ClassLength

require_relative 'sandbox_helper'

module PresetIntegration
  # The SandboxPolicy IR and the backends' translation of it (1072).
  class SandboxPolicyTest < Minitest::Test
    Policy = Cosmos::Llm::Tool::Preset::SandboxPolicy
    GOLDEN = File.expand_path('../golden/sandbox_policy.json', __dir__)

    def test_the_golden_file_round_trips
      golden = JSON.parse(File.read(GOLDEN))
      policies = golden.map { |h| Policy.from_h(h) }

      assert_equal golden, policies.map(&:to_h)
      assert_equal golden, JSON.parse(JSON.generate(policies.map(&:to_h)))
      assert_equal(policies, policies.map { |p| Policy.from_h(JSON.parse(JSON.generate(p.to_h))) })
    end

    def test_the_presets
      assert_equal({ 'type' => 'none' }, Policy.isolated.to_h['network'])
      assert_equal ['.'], Policy.isolated.writable
      assert_equal [['.'], []], [Policy.read_only.readable, Policy.read_only.writable]
      assert_equal :all, Policy.online.network.type
      assert_equal 5_000, Policy.isolated(timeout_ms: 5_000).timeout_ms
    end

    def test_paths_are_normalized_and_escapes_refused
      policy = Policy.new(name: 'p', readable: ['./src/', 'src', '/opt//data/'], writable: ['out/./'])

      assert_equal ['src', '/opt/data'], policy.readable
      assert_equal ['out'], policy.writable
      assert_equal %w[src /opt/data out], policy.visible
      assert_raises(ArgumentError) { Policy.new(name: 'p', readable: ['../etc']) }
      assert_raises(ArgumentError) { Policy.new(name: 'p', writable: ['a/../../b']) }
      assert_raises(ArgumentError) { Policy.new(name: 'Bad Name') }
      assert_raises(ArgumentError) { Policy.new(name: 'p', timeout_ms: 0) }
    end

    def test_networks
      assert_equal %w[a.org b.org], Policy.new(name: 'p', network: %w[B.org a.org a.org]).network.hosts
      assert_equal :none, Policy.new(name: 'p', network: 'none').network.type
      assert_raises(ArgumentError) { Policy.new(name: 'p', network: []) }
      assert_raises(ArgumentError) { Policy.new(name: 'p', network: :some) }
    end

    def test_the_summary_and_digest
      policy = Policy.new(name: 'web', readable: ['/opt/data'], writable: ['.'], network: %w[pypi.org],
                          timeout_ms: 90_000, env: { 'MODE' => 'ci' })

      assert_equal 'web: reads and writes the workspace; reads /opt/data; network: pypi.org; timeout 90 s; env: MODE',
                   policy.summary
      assert_equal 'isolated: reads and writes the workspace; network: none; timeout 30 s', Policy.isolated.summary
      assert_match(/\Asha256:\h{64}\z/, policy.digest)
      refute_equal policy.digest, policy.with(timeout_ms: 1).digest
      assert_equal policy.digest, Policy.from_h(policy.to_h).digest
    end
  end

  # Backends, mounts and the host process runner.
  class SandboxBackendTest < Minitest::Test
    Preset = Cosmos::Llm::Tool::Preset
    Sandbox = Preset::Sandbox
    Policy = Preset::SandboxPolicy

    # Records the argv instead of running it.
    class RecordingSpawn
      attr_reader :calls

      def initialize
        @calls = []
      end

      def call(argv, timeout_ms:, on_line: nil, limit: nil)
        @calls << { argv: argv, timeout_ms: timeout_ms, on_line: on_line, limit: limit }
        Sandbox::Result.new(exit_code: 0, stdout: "ok\n")
      end
    end

    def setup
      @dir = Dir.mktmpdir('sandbox-test')
      @spawn = RecordingSpawn.new
    end

    def teardown
      FileUtils.remove_entry(@dir)
    end

    def bwrap
      Sandbox::Bubblewrap.new(bwrap: '/bin/sh', system_paths: ['/usr'], spawn: @spawn)
    end

    def test_mounts_follow_the_policy
      data = File.join(@dir, 'data')
      FileUtils.mkdir_p(data)
      policy = Policy.new(name: 'p', readable: ['.', data, '/no/such/host/dir'], writable: ['out'])
      mounts = Sandbox.mounts(policy, dir: @dir, system_paths: ['/usr', '/no/such/dir'])

      assert_equal([['/usr', '/usr', false], [@dir, '/workspace', false],
                    [File.join(@dir, 'out'), '/workspace/out', true],
                    [data, data, false]],
                   mounts.map { |m| [m.source, m.target, m.writable] })
      assert File.directory?(File.join(@dir, 'out')), 'a writable subdirectory is created'
    end

    def test_bubblewrap_argv_without_network
      bwrap.run(%w[/bin/sh -c ls], policy: Policy.isolated(env: { 'MODE' => 'x' }), dir: @dir)
      argv = @spawn.calls.first[:argv]

      assert_equal ['/bin/sh', '--die-with-parent', '--new-session', '--unshare-all', '--clearenv'], argv.first(5)
      refute_includes argv, '--share-net'
      assert_equal ['--setenv', 'MODE', 'x'], argv.each_slice(1).to_a.flatten[argv.index('MODE') - 1, 3]
      assert_includes argv.each_cons(3).to_a, ['--ro-bind', '/usr', '/usr']
      assert_includes argv.each_cons(3).to_a, ['--bind', @dir, '/workspace']
      assert_equal ['--chdir', '/workspace', '--', '/bin/sh', '-c', 'ls'], argv.last(6)
      assert_equal 30_000, @spawn.calls.first[:timeout_ms]
    end

    def test_bubblewrap_shares_the_network_only_when_allowed
      bwrap.run(%w[true], policy: Policy.online, dir: @dir)

      assert_includes @spawn.calls.first[:argv], '--share-net'
    end

    def test_a_read_only_policy_binds_the_workspace_read_only
      bwrap.run(%w[true], policy: Policy.read_only, dir: @dir)

      assert_includes @spawn.calls.first[:argv].each_cons(3).to_a, ['--ro-bind', @dir, '/workspace']
    end

    def test_the_timeout_can_shorten_the_policy_limit_but_not_extend_it
      bwrap.run(%w[true], policy: Policy.isolated, dir: @dir, timeout_ms: 1_000)
      bwrap.run(%w[true], policy: Policy.isolated, dir: @dir, timeout_ms: 999_000)

      assert_equal([1_000, 30_000], @spawn.calls.map { |c| c[:timeout_ms] })
    end

    def test_gvisor_bundle_and_argv
      gvisor = Sandbox::Gvisor.new(runsc: 'runsc', system_paths: ['/usr'])
      config = gvisor.oci_config(%w[/bin/sh -c ls], Policy.isolated,
                                 Sandbox.mounts(Policy.isolated, dir: @dir, system_paths: ['/usr']))

      assert_equal %w[/bin/sh -c ls], config[:process][:args]
      assert_equal '/workspace', config[:process][:cwd]
      assert config[:root][:readonly]
      assert_includes config[:mounts], { destination: '/workspace', type: 'bind', source: @dir, options: %w[rbind rw] }
      assert_includes config[:mounts], { destination: '/usr', type: 'bind', source: '/usr', options: %w[rbind ro] }
      assert_includes config[:process][:env], 'HOME=/tmp'
      assert_equal %w[runsc --rootless --network=none --ignore-cgroups run --bundle B id],
                   gvisor.runsc_argv(Policy.isolated, 'B', 'id')
      assert_includes gvisor.runsc_argv(Policy.online, 'B', 'id'), '--network=host'
    end

    def test_without_the_runtime_supported_is_false_and_run_raises
      [Sandbox::Gvisor.new(runsc: 'no-such-runsc-binary', spawn: @spawn),
       Sandbox::Bubblewrap.new(bwrap: 'no-such-bwrap-binary', spawn: @spawn)].each do |backend|
        refute backend.supported?
        error = assert_raises(Sandbox::Unsupported) do
          backend.run(%w[/bin/sh -c true], policy: Policy.isolated, dir: @dir)
        end
        assert_includes error.message, 'not available'
        assert_raises(Sandbox::Unsupported) { Sandbox.verify!(backend) }
      end
      assert_empty @spawn.calls, 'nothing ran, sandboxed or not'
    end

    def test_a_network_allowlist_is_refused_not_widened
      policy = Policy.new(name: 'registry', writable: ['.'], network: %w[pypi.org])

      assert_match(/cannot limit the network/, bwrap.unsupported_reason(policy))
      assert_raises(Sandbox::Unsupported) { bwrap.run(%w[true], policy: policy, dir: @dir) }
      assert_raises(Sandbox::Unsupported) { Sandbox.verify!(bwrap, Policy.isolated, policy) }
      assert_empty @spawn.calls
      assert Sandbox.verify!(bwrap, Policy.isolated, Policy.online)
    end

    def test_network_failures_are_recognized_only_without_a_network
      blocked = Sandbox::Result.new(exit_code: 6, stderr: 'curl: (6) Could not resolve host: example.com')

      assert Sandbox.network_blocked?(Policy.isolated, blocked)
      refute Sandbox.network_blocked?(Policy.online, blocked)
      refute Sandbox.network_blocked?(Policy.isolated, Sandbox::Result.new(exit_code: 1, stderr: 'syntax error'))
    end

    def test_head_tail_keeps_both_ends
      buffer = Sandbox::HeadTail.new(10)
      buffer << 'abcdefghij'
      buffer << 'klmnopqrstuvwxyz'

      assert_equal 26, buffer.size
      assert_equal 16, buffer.omitted
      assert_equal "abcde\n... [16 characters omitted] ...\nvwxyz", buffer.to_s
      small = Sandbox::HeadTail.new(10).tap { |b| b << 'abc' }
      assert_equal ['abc', 0], [small.to_s, small.omitted]
    end

    def test_spawn_streams_lines_truncates_and_reports_the_exit_code
      lines = []
      result = Sandbox::Spawn.call(['/bin/sh', '-c', 'echo one; echo two >&2; seq 1 5000; exit 3'],
                                   timeout_ms: 10_000, on_line: ->(stream, line) { lines << [stream, line] },
                                   limit: 100)

      assert_equal 3, result.exit_code
      refute result.success?
      assert_includes lines, [:stdout, "one\n"]
      assert_includes lines, [:stderr, "two\n"]
      assert result.stdout.start_with?("one\n1\n")
      assert result.stdout.end_with?("5000\n")
      assert_operator result.stdout_omitted, :>, 0
      assert_equal "two\n", result.stderr
    end

    def test_spawn_kills_the_process_group_on_timeout
      result = Sandbox::Spawn.call(['/bin/sh', '-c', 'sleep 30 & sleep 30'], timeout_ms: 200)

      assert result.timed_out
      assert_equal(-1, result.exit_code)
      assert_operator result.duration_ms, :<, 5_000
    end
  end
end
# rubocop:enable Metrics/AbcSize, Metrics/MethodLength, Metrics/ClassLength
