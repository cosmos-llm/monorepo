# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'tmpdir'
require_relative 'sandbox_policy'
require_relative 'sandbox'

module Cosmos
  module Llm
    module Tool
      module Preset
        # Installs package sets once and keeps them, for +run_code+.
        #
        # A set (+gems: %w[nokogiri]+) is installed into
        # +<root>/<kind>-<digest>+, where the digest covers the kind and the
        # sorted package list, so the same set is installed once and reused
        # across calls and processes. The install runs in its own sandbox
        # ({.install_policy}: write the staging directory, network only to
        # the registry), which is renamed into place only when it succeeds.
        # Calls then mount it read-only.
        #
        # The built-in backends cannot limit the network to a registry (no
        # egress proxy), so they refuse the default install policy; pass
        # +install_policy:+ with +network: :all+ to accept a full network for
        # installs, or fill the cache another way.
        class PackageCache
          # An install failed; the message has the tail of its output.
          class InstallError < StandardError; end

          # Package registries, by kind.
          REGISTRIES = {
            'gems' => %w[rubygems.org index.rubygems.org],
            'python' => %w[pypi.org files.pythonhosted.org],
            'npm' => %w[registry.npmjs.org]
          }.freeze

          # The install command, by kind (run in the staging directory).
          INSTALL = {
            'gems' => %w[gem install --no-document --install-dir /workspace],
            'python' => %w[python3 -m pip install --no-cache-dir --target /workspace],
            'npm' => %w[npm install --no-audit --no-fund --prefix /workspace]
          }.freeze

          # The variable that makes a mounted set visible, by kind.
          ENVIRONMENT = {
            'gems' => %w[GEM_PATH /packages/gems],
            'python' => %w[PYTHONPATH /packages/python],
            'npm' => %w[NODE_PATH /packages/npm/node_modules]
          }.freeze

          # The policy an install of +kind+ runs under.
          #
          # @param kind [String]
          # @return [SandboxPolicy]
          def self.install_policy(kind)
            SandboxPolicy.new(name: "install_#{kind}", writable: ['.'], network: REGISTRIES.fetch(kind),
                              timeout_ms: 600_000)
          end

          # The environment that makes mounted package sets visible.
          #
          # @param kinds [Array<String>]
          # @return [Hash{String=>String}]
          def self.environment(kinds)
            kinds.to_h { |kind| ENVIRONMENT.fetch(kind) }
          end

          # @return [String]
          attr_reader :root

          # @param backend [#run]
          # @param root [String]
          # @param install_policy [SandboxPolicy, nil] used for every kind instead of {.install_policy}
          def initialize(backend:, root: File.join(Dir.tmpdir, 'cosmos-llm-packages'), install_policy: nil)
            @backend = backend
            @root = root
            @install_policy = install_policy
            @lock = Mutex.new
          end

          # Installs every set in +packages+ that is not cached yet.
          #
          # @param packages [Hash{Symbol=>Array<String>}]
          # @return [Hash{String=>String}] kind => cache directory
          # @raise [InstallError]
          def ensure_all(packages)
            packages.to_h { |kind, list| [kind.to_s, ensure_set(kind.to_s, Array(list).map(&:to_s))] }
          end

          # The cache directory of one set, installing it first if needed.
          #
          # @param kind [String]
          # @param list [Array<String>]
          # @return [String]
          # @raise [InstallError]
          def ensure_set(kind, list)
            raise InstallError, "unknown package kind #{kind}; known: #{INSTALL.keys.join(', ')}" unless
              INSTALL.key?(kind)

            target = path_for(kind, list)
            @lock.synchronize { install(kind, list, target) unless File.exist?(File.join(target, '.complete')) }
            target
          end

          # @return [String] where the set +list+ of +kind+ is cached
          def path_for(kind, list)
            File.join(root, "#{kind}-#{Digest::SHA256.hexdigest(JSON.generate([kind, list.sort]))[0, 16]}")
          end

          private

          def install(kind, list, target)
            FileUtils.mkdir_p(root)
            staging = Dir.mktmpdir("#{File.basename(target)}-", root)
            run_install(kind, list, staging)
            File.write(File.join(staging, '.complete'), JSON.generate(list.sort))
            FileUtils.rm_rf(target)
            File.rename(staging, target)
          ensure
            FileUtils.rm_rf(staging) if staging && File.exist?(staging)
          end

          def run_install(kind, list, staging)
            policy = @install_policy || self.class.install_policy(kind)
            result = @backend.run(INSTALL.fetch(kind) + list, policy: policy, dir: staging)
            return if result.success?

            raise InstallError, "installing #{kind} #{list.join(' ')} failed (exit #{result.exit_code}): " \
                                "#{result.stderr[-2000..] || result.stderr}"
          rescue Sandbox::Unsupported => e
            raise InstallError, "cannot install #{kind} packages: #{e.message}"
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
