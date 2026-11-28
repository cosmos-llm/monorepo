# frozen_string_literal: true

require 'digest'
require 'json'
require_relative 'sandbox_network'

module Cosmos
  module Llm
    module Tool
      module Preset
        # What a sandboxed command may touch: plain data, the IR between a
        # tool (+exec+, +run_code+) and the {Sandbox} backend that enforces it.
        #
        # - +readable+ and +writable+ are paths. A relative path is inside the
        #   run directory (the workspace copy for +exec+, a fresh directory
        #   for +run_code+), mounted at +/workspace+; +"."+ is all of it. An
        #   absolute path is a host path, mounted at the same place. A
        #   writable path is readable too. Nothing else of the host is
        #   visible, apart from the backend's read-only system directories
        #   (interpreters and libraries).
        # - +network+ is a {SandboxNetwork}: +none+, +all+, or +allow+ with a list of hosts. The
        #   built-in backends enforce +none+ and +all+ and refuse an +allow+
        #   list (they have no egress proxy yet): they never run with a wider
        #   network than the policy says.
        # - +timeout_ms+ is the longest a command may run; a tool's own
        #   +timeout+ argument can only shorten it.
        # - +env+ is added to the sandbox's minimal environment. The host's
        #   environment is never passed through.
        #
        # The JSON shape ({#to_h}) is the contract (+network+ tagged by
        # +type+, as the Rust IRs are); +test/golden/sandbox_policy.json+
        # round-trips it. There is no Rust counterpart yet.
        #
        # @example
        #   policy = SandboxPolicy.new(name: 'online', writable: ['.'], network: :all, timeout_ms: 120_000)
        #   policy.summary # => "online: reads and writes the workspace; network: any host; timeout 120 s"
        SandboxPolicy = Data.define(:name, :description, :readable, :writable, :network, :timeout_ms, :env) do
          def initialize(name:, description: nil, readable: [], writable: [], network: :none, # rubocop:disable Metrics/ParameterLists
                         timeout_ms: SandboxPolicy::DEFAULT_TIMEOUT_MS, env: {})
            super(name: SandboxPolicy.check_name(name), description: description&.to_s,
                  readable: SandboxPolicy.paths(readable), writable: SandboxPolicy.paths(writable),
                  network: SandboxNetwork.coerce(network), timeout_ms: SandboxPolicy.check_timeout(timeout_ms),
                  env: env.to_h { |k, v| [k.to_s, v.to_s] }.sort.to_h.freeze)
          end

          # The default for +exec+ and +run_code+: read and write the run
          # directory, no network.
          #
          # @return [SandboxPolicy]
          def self.isolated(**options)
            new(name: 'isolated', writable: ['.'], **options)
          end

          # Read the run directory, write nothing, no network.
          #
          # @return [SandboxPolicy]
          def self.read_only(**options)
            new(name: 'read_only', readable: ['.'], **options)
          end

          # Read and write the run directory, with any host on the network.
          #
          # @return [SandboxPolicy]
          def self.online(**options)
            new(name: 'online', writable: ['.'], network: :all, **options)
          end

          # @param hash [Hash] the {#to_h} shape (string or symbol keys)
          # @return [SandboxPolicy]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(name: h.fetch('name'), description: h['description'], readable: h['readable'] || [],
                writable: h['writable'] || [], network: h['network'] || :none,
                timeout_ms: h['timeout_ms'] || DEFAULT_TIMEOUT_MS, env: h['env'] || {})
          end

          # @api private
          def self.paths(list)
            Array(list).map { |path| SandboxPolicy.normalize(path.to_s) }.uniq.freeze
          end

          # +.+ for the run directory, a clean relative path inside it, or an
          # absolute host path.
          #
          # @api private
          def self.normalize(path)
            raise ArgumentError, "a sandbox path cannot be empty or hold a null byte: #{path.inspect}" if
              path.empty? || path.include?("\0")

            parts = path.split('/') - ['', '.']
            raise ArgumentError, "a sandbox path cannot contain '..': #{path}" if parts.include?('..')
            return "/#{parts.join('/')}" if path.start_with?('/')

            parts.empty? ? '.' : parts.join('/')
          end

          # @api private
          def self.check_name(name)
            name = name.to_s
            return name if name.match?(SandboxPolicy::NAME)

            raise ArgumentError, "sandbox name #{name.inspect} must match #{SandboxPolicy::NAME.inspect}"
          end

          # @api private
          def self.check_timeout(timeout_ms)
            raise ArgumentError, 'timeout_ms must be a positive Integer' unless
              timeout_ms.is_a?(Integer) && timeout_ms.positive?

            timeout_ms
          end

          # @api private
          def self.labels(paths)
            paths.map { |path| path == '.' ? 'the workspace' : path }.join(', ')
          end

          # Every path the sandbox can read (+readable+ and +writable+).
          #
          # @return [Array<String>]
          def visible
            (readable + writable).uniq
          end

          # @param path [String] a {.normalize}d path
          # @return [Boolean]
          def writable?(path)
            writable.include?(path)
          end

          # @return [Hash] string keys, the IR shape
          def to_h
            hash = { 'name' => name }
            hash['description'] = description if description
            hash.merge('readable' => readable, 'writable' => writable, 'network' => network.to_h,
                       'timeout_ms' => timeout_ms, 'env' => env)
          end

          # +"sha256:<hex>"+ of {#to_h} as sorted-key JSON.
          #
          # @return [String]
          def digest
            "sha256:#{Digest::SHA256.hexdigest(JSON.generate(to_h.sort.to_h))}"
          end

          # What the policy allows, in one line a person can approve.
          #
          # @return [String]
          def summary
            parts = [access_summary, "network: #{network.summary}", "timeout #{timeout_label} s"]
            parts << "env: #{env.keys.join(', ')}" unless env.empty?
            "#{name}: #{parts.join('; ')}"
          end

          private

          def timeout_label
            (timeout_ms % 1000).zero? ? timeout_ms / 1000 : (timeout_ms / 1000.0).round(1)
          end

          def access_summary
            read_only = readable - writable
            parts = []
            parts << "reads and writes #{SandboxPolicy.labels(writable)}" unless writable.empty?
            parts << "reads #{SandboxPolicy.labels(read_only)}" unless read_only.empty?
            parts.empty? ? 'sees no files' : parts.join('; ')
          end
        end

        # The default {SandboxPolicy#timeout_ms}.
        SandboxPolicy::DEFAULT_TIMEOUT_MS = 30_000
        # What a sandbox name may be: it is the value of a tool's +sandbox+ argument.
        SandboxPolicy::NAME = /\A[a-z][a-z0-9_-]{0,63}\z/.freeze
        # The network type of a {SandboxPolicy} (see {SandboxNetwork}).
        SandboxPolicy::Network = SandboxNetwork
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
