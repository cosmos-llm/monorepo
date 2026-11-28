# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'securerandom'
require 'tmpdir'

module Cosmos
  module Llm
    module Tool
      module Preset
        # The built-in backends (see {Sandbox}).
        module Sandbox
          # What the two backends share: the host check, the policy check and
          # timeouts.
          #
          # @api private
          class Backend
            # @param program [String] the runtime's executable
            # @param system_paths [Array<String>]
            # @param path [String] +PATH+ inside the sandbox
            # @param spawn [#call] runs the host process ({Spawn})
            # @param limit [Integer, nil] output limit per stream
            def initialize(program:, system_paths: SYSTEM_PATHS, path: DEFAULT_PATH, spawn: Spawn, limit: OUTPUT_LIMIT)
              @program = program
              @system_paths = system_paths
              @path = path
              @spawn = spawn
              @limit = limit
            end

            # @return [Boolean] the runtime is on this host
            def supported?
              !Sandbox.which(@program).nil?
            end

            # Network allowlists need an egress proxy, which the built-in
            # backends do not have; they refuse such a policy rather than
            # open the whole network.
            #
            # @param policy [SandboxPolicy]
            # @return [String, nil]
            def unsupported_reason(policy)
              return nil unless policy.network.type == :allow

              "the #{name} backend cannot limit the network to #{policy.network.hosts.join(', ')} " \
                '(no egress proxy); use network :none or :all'
            end

            # @return [Result]
            # @raise [Unsupported]
            def run(argv, policy:, dir:, mounts: [], timeout_ms: nil, on_line: nil) # rubocop:disable Metrics/ParameterLists
              Sandbox.verify!(self, policy)
              timeout_ms = [timeout_ms || policy.timeout_ms, policy.timeout_ms].min
              launch(Array(argv).map(&:to_s), policy, Sandbox.mounts(policy, dir: dir, system_paths: @system_paths,
                                                                             extra: mounts), timeout_ms, on_line)
            end

            private

            def environment(policy)
              Sandbox.environment(policy, path: @path)
            end

            def cwd(policy)
              policy.visible.include?('.') ? WORKDIR : '/tmp'
            end

            def spawn(argv, timeout_ms, on_line)
              @spawn.call(argv, timeout_ms: timeout_ms, on_line: on_line, limit: @limit)
            end
          end

          # gVisor: each command runs in a fresh +runsc --rootless+ container
          # built from the policy (an empty read-only root, the {SYSTEM_PATHS}
          # and the policy's mounts, +/tmp+ as tmpfs). +network: none+ is
          # +--network=none+; +all+ is +--network=host+ (the only other mode
          # rootless runsc offers).
          class Gvisor < Backend
            # @param runsc [String]
            # @param options [Hash] see {Backend#initialize}
            def initialize(runsc: 'runsc', **options)
              super(program: runsc, **options)
            end

            # @return [String]
            def name
              'gvisor'
            end

            # The OCI runtime spec for one run.
            #
            # @param argv [Array<String>]
            # @param policy [SandboxPolicy]
            # @param mounts [Array<Mount>]
            # @return [Hash]
            def oci_config(argv, policy, mounts)
              { ociVersion: '1.0.2',
                process: { terminal: false, user: { uid: 0, gid: 0 }, args: argv,
                           env: environment(policy).map { |k, v| "#{k}=#{v}" }, cwd: cwd(policy) },
                root: { path: 'rootfs', readonly: true },
                mounts: BASE_MOUNTS + mounts.map { |m| oci_mount(m) },
                linux: linux_spec }
            end

            # +/proc+ and a tmpfs +/tmp+, in every container.
            BASE_MOUNTS = [{ destination: '/proc', type: 'proc', source: 'proc', options: [] },
                           { destination: '/tmp', type: 'tmpfs', source: 'tmpfs', options: %w[nosuid nodev] }].freeze

            # The +runsc+ argv for a container +id+ whose bundle is at +bundle+.
            #
            # @return [Array<String>]
            def runsc_argv(policy, bundle, id)
              network = policy.network.none? ? 'none' : 'host'
              [@program, '--rootless', "--network=#{network}", '--ignore-cgroups', 'run', '--bundle', bundle, id]
            end

            private

            def launch(argv, policy, mounts, timeout_ms, on_line)
              bundle = Dir.mktmpdir('cosmos-llm-oci-')
              FileUtils.mkdir_p(File.join(bundle, 'rootfs'))
              File.write(File.join(bundle, 'config.json'), JSON.generate(oci_config(argv, policy, mounts)))
              id = "cosmos-llm-#{SecureRandom.hex(8)}"
              begin
                spawn(runsc_argv(policy, bundle, id), timeout_ms, on_line)
              ensure
                cleanup(id, bundle)
              end
            end

            def linux_spec
              { namespaces: %w[pid ipc uts mount user network].map { |t| { type: t } },
                uidMappings: [{ hostID: Process.uid, containerID: 0, size: 1 }],
                gidMappings: [{ hostID: Process.gid, containerID: 0, size: 1 }] }
            end

            def oci_mount(mount)
              { destination: mount.target, type: 'bind', source: mount.source,
                options: ['rbind', mount.writable ? 'rw' : 'ro'] }
            end

            def cleanup(id, bundle)
              system(@program, '--rootless', 'kill', id, 'KILL', out: File::NULL, err: File::NULL)
              system(@program, '--rootless', 'delete', '--force', id, out: File::NULL, err: File::NULL)
            rescue SystemCallError
              nil
            ensure
              FileUtils.rm_rf(bundle)
            end
          end

          # Bubblewrap: each command runs under +bwrap+ in new namespaces
          # (+--unshare-all+, so no network unless the policy allows it), with
          # a clean environment, the {SYSTEM_PATHS} read-only and only the
          # policy's paths mounted. Cheaper than gVisor and available on more
          # hosts, but the commands use the host kernel directly.
          class Bubblewrap < Backend
            # @param bwrap [String]
            # @param options [Hash] see {Backend#initialize}
            def initialize(bwrap: 'bwrap', **options)
              super(program: bwrap, **options)
            end

            # @return [String]
            def name
              'bubblewrap'
            end

            # The +bwrap+ argv for one run.
            #
            # @param argv [Array<String>]
            # @param policy [SandboxPolicy]
            # @param mounts [Array<Mount>]
            # @return [Array<String>]
            def bwrap_argv(argv, policy, mounts)
              args = [@program, '--die-with-parent', '--new-session', '--unshare-all']
              args << '--share-net' unless policy.network.none?
              args << '--clearenv'
              environment(policy).each { |k, v| args.push('--setenv', k, v) }
              args.push('--proc', '/proc', '--dev', '/dev', '--tmpfs', '/tmp')
              mounts.each { |m| args.push(m.writable ? '--bind' : '--ro-bind', m.source, m.target) }
              args.push('--chdir', cwd(policy), '--', *argv)
            end

            private

            def launch(argv, policy, mounts, timeout_ms, on_line)
              spawn(bwrap_argv(argv, policy, mounts), timeout_ms, on_line)
            end
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
