# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'securerandom'
require 'tmpdir'
require_relative 'sandbox_policy'

module Cosmos
  module Llm
    module Tool
      module Preset
        # Runs a command under a {SandboxPolicy}.
        #
        # A backend is any object with:
        #
        # - +name+ (a String);
        # - +supported?+: whether this host can run it at all (the runtime is
        #   installed);
        # - +unsupported_reason(policy)+: nil, or why it cannot enforce
        #   +policy+;
        # - +run(argv, policy:, dir:, mounts: [], timeout_ms: nil, on_line: nil)+
        #   returning a {Result}. +dir+ is the run directory on the host, seen
        #   as +/workspace+ inside. +mounts+ are extra read-only {Mount}s (a
        #   package cache, attachments). +on_line+ gets +(stream, line)+ as
        #   output arrives.
        #
        # +run+ raises {Unsupported} when the host or the policy is not
        # supported. **It never falls back to running unsandboxed.** Call
        # {.verify!} at boot so an unsupported setup fails at deploy time.
        #
        # Two backends ship: {Gvisor} (the default: +runsc --rootless+, a
        # user-space kernel) and {Bubblewrap} (+bwrap+ namespaces, for hosts
        # without gVisor; weaker isolation, since the commands talk to the
        # host kernel).
        #
        # @example
        #   backend = Preset::Sandbox.default
        #   Preset::Sandbox.verify!(backend, Preset::SandboxPolicy.isolated)
        #   backend.run(%w[/bin/sh -c ls], policy: Preset::SandboxPolicy.isolated, dir: Dir.pwd)
        module Sandbox
          # Where the run directory appears inside the sandbox.
          WORKDIR = '/workspace'

          # Host directories mounted read-only so programs can run, when they
          # exist. +/etc+ as a whole is left out: it holds the host's secrets.
          SYSTEM_PATHS = %w[
            /bin /sbin /usr /lib /lib32 /lib64 /libx32 /etc/alternatives /etc/ssl /etc/ca-certificates
            /etc/ld.so.cache /etc/ld.so.conf /etc/ld.so.conf.d /etc/localtime /nix/store /run/current-system
          ].freeze

          # Mounted read-only as well when the policy allows a network.
          NETWORK_PATHS = %w[/etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/services /etc/protocols].freeze

          # The +PATH+ inside the sandbox.
          DEFAULT_PATH = '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/run/current-system/sw/bin'

          # Output that means a program tried the network and could not reach it.
          NETWORK_FAILURE = Regexp.union(
            /Could not resolve host/i, /Temporary failure in name resolution/i, /Name or service not known/i,
            /Network is unreachable/i, /nodename nor servname/i, /getaddrinfo/i, /EAI_AGAIN/, /ENETUNREACH/,
            /Failed to establish a new connection/i, /No address associated with hostname/i,
            /Could not connect to/i, /Connection refused/i
          )

          # The host or the policy is not supported by a backend. Nothing ran.
          class Unsupported < StandardError; end

          # A host directory seen inside the sandbox.
          Mount = Data.define(:source, :target, :writable) do
            def initialize(source:, target:, writable: false)
              super(source: source.to_s, target: target.to_s, writable: writable ? true : false)
            end

            # @return [Hash]
            def to_h
              { 'source' => source, 'target' => target, 'writable' => writable }
            end
          end

          # What a sandboxed command did. +stdout+ and +stderr+ are each kept
          # head and tail ({HeadTail}); +*_omitted+ counts the characters cut
          # from the middle.
          Result = Data.define(:exit_code, :stdout, :stderr, :timed_out, :duration_ms, :stdout_omitted,
                               :stderr_omitted) do
            def initialize(exit_code:, stdout: '', stderr: '', timed_out: false, duration_ms: 0, # rubocop:disable Metrics/ParameterLists
                           stdout_omitted: 0, stderr_omitted: 0)
              super
            end

            # @return [Boolean] exit 0 within the time limit
            def success?
              exit_code.zero? && !timed_out
            end
          end

          # The default output limit, per stream, in characters.
          OUTPUT_LIMIT = 20_000

          class << self
            # The default backend ({Gvisor}).
            #
            # @return [Gvisor]
            def default
              Gvisor.new
            end

            # Raises unless +backend+ can run on this host and enforce every
            # policy in +policies+.
            #
            # @param backend [#supported?, #unsupported_reason]
            # @param policies [Array<SandboxPolicy>]
            # @return [true]
            # @raise [Unsupported]
            def verify!(backend, *policies)
              raise Unsupported, "the #{backend.name} sandbox is not available on this host" unless backend.supported?

              policies.flatten.each do |policy|
                reason = backend.unsupported_reason(policy)
                raise Unsupported, "sandbox #{policy.name}: #{reason}" if reason
              end
              true
            end

            # The absolute path of +program+ on +PATH+, or nil.
            #
            # @param program [String]
            # @return [String, nil]
            def which(program)
              return (File.executable?(program) ? program : nil) if program.include?('/')

              ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).each do |dir|
                path = File.join(dir, program)
                return path if File.file?(path) && File.executable?(path)
              end
              nil
            end

            # The mounts a policy gives, in mount order (parents before
            # children): system paths read-only, then the run directory's
            # paths and the host paths it names.
            #
            # @param policy [SandboxPolicy]
            # @param dir [String] the run directory on the host
            # @param system_paths [Array<String>]
            # @param extra [Array<Mount>]
            # @return [Array<Mount>]
            def mounts(policy, dir:, system_paths: SYSTEM_PATHS, extra: [])
              own = policy.visible.filter_map { |path| policy_mount(policy, path, dir) }
              system_mounts(policy, system_paths) +
                (own + extra).each_with_index.sort_by { |m, i| [m.target.count('/'), i] }.map(&:first)
            end

            # The environment inside the sandbox: a minimal base plus the
            # policy's +env+.
            #
            # @param policy [SandboxPolicy]
            # @param path [String] the +PATH+
            # @return [Hash{String=>String}]
            def environment(policy, path: DEFAULT_PATH)
              { 'PATH' => path, 'HOME' => '/tmp', 'TMPDIR' => '/tmp', 'TERM' => 'dumb', 'NO_COLOR' => '1',
                'LANG' => 'C.UTF-8', 'PAGER' => 'cat', 'GIT_PAGER' => 'cat' }.merge(policy.env)
            end

            # Whether +result+ looks like a program was refused the network
            # because +policy+ has none.
            #
            # @param policy [SandboxPolicy]
            # @param result [Result]
            # @return [Boolean]
            def network_blocked?(policy, result)
              return false unless policy.network.none? && !result.success?

              [result.stdout, result.stderr].any? { |text| text.match?(NETWORK_FAILURE) }
            end

            # A Proc that streams lines as tool progress (+Tool.progress+),
            # up to +limit+ lines.
            #
            # @param limit [Integer]
            # @return [Proc]
            def progress_lines(limit: 500)
              sent = 0
              lambda do |_stream, line|
                next unless Cosmos::Llm::Tool.respond_to?(:progress)

                sent += 1
                if sent <= limit
                  Cosmos::Llm::Tool.progress(line.chomp)
                elsif sent == limit + 1
                  Cosmos::Llm::Tool.progress("(output continues; only the first #{limit} lines are streamed)")
                end
              end
            end

            private

            def system_mounts(policy, system_paths)
              paths = system_paths + (policy.network.none? ? [] : NETWORK_PATHS)
              paths.select { |path| File.exist?(path) }.map { |path| Mount.new(source: path, target: path) }
            end

            def policy_mount(policy, path, dir)
              if path.start_with?('/')
                return nil unless File.exist?(path)

                return Mount.new(source: path, target: path, writable: policy.writable?(path))
              end

              source = path == '.' ? dir : File.join(dir, path)
              FileUtils.mkdir_p(source)
              target = path == '.' ? WORKDIR : File.join(WORKDIR, path)
              Mount.new(source: source, target: target, writable: policy.writable?(path))
            end
          end

          # Keeps the first and last +limit / 2+ characters of a stream, so a
          # command that prints megabytes costs neither memory nor context.
          class HeadTail
            # @return [Integer] characters seen
            attr_reader :size

            # @param limit [Integer, nil] nil keeps everything
            def initialize(limit = OUTPUT_LIMIT)
              @limit = limit
              @head = +''
              @tail = +''
              @size = 0
            end

            # @param text [String]
            # @return [void]
            def <<(text)
              text = Sandbox.scrub(text)
              @size += text.length
              return @head << text if @limit.nil?

              rest = fill_head(text)
              joined = @tail + rest
              @tail = joined[-(@limit - (@limit / 2))..] || joined
            end

            # @return [Integer] characters cut from the middle
            def omitted
              [@size - @head.length - @tail.length, 0].max
            end

            # @return [String]
            def to_s
              return @head + @tail if omitted.zero?

              "#{@head}\n... [#{omitted} characters omitted] ...\n#{@tail}"
            end

            private

            # Adds what fits to the head; returns the rest.
            def fill_head(text)
              room = (@limit / 2) - @head.length
              return text unless room.positive?

              @head << text[0, room]
              text[room..] || ''
            end
          end

          # Valid UTF-8 for +text+, with bad bytes replaced.
          #
          # @api private
          def self.scrub(text)
            text = text.dup.force_encoding(Encoding::UTF_8)
            text.valid_encoding? ? text : text.scrub('?')
          end

          # Runs a host process: its output streamed line by line, kept head
          # and tail, and the whole process group killed on timeout. The
          # backends build the +argv+ that enters the sandbox; this runs it.
          module Spawn
            # Seconds between SIGTERM and SIGKILL on timeout.
            GRACE = 2

            # @param argv [Array<String>]
            # @param timeout_ms [Integer]
            # @param on_line [#call, nil] gets +(:stdout or :stderr, line)+
            # @param limit [Integer, nil] {HeadTail} limit per stream
            # @param env [Hash] for the host process
            # @return [Result]
            def self.call(argv, timeout_ms:, on_line: nil, limit: OUTPUT_LIMIT, env: {})
              started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              out = HeadTail.new(limit)
              err = HeadTail.new(limit)
              status, timed_out = capture(argv, env, timeout_ms) do |stdout, stderr|
                [reader(stdout, out, :stdout, on_line), reader(stderr, err, :stderr, on_line)]
              end
              finish(status, timed_out, out, err, started)
            end

            # Starts +argv+ in its own process group; the block starts the
            # readers of its stdout and stderr.
            #
            # @api private
            def self.capture(argv, env, timeout_ms)
              Open3.popen3(env, *argv, pgroup: true) do |stdin, stdout, stderr, thread|
                stdin.close
                readers = yield(stdout, stderr)
                waited = wait(thread, timeout_ms)
                readers.each { |r| r.join(1) }
                waited
              end
            end

            # @api private
            def self.reader(io, buffer, stream, on_line)
              Thread.new do
                io.each_line do |line|
                  buffer << line
                  on_line&.call(stream, Sandbox.scrub(line))
                end
              rescue IOError
                nil
              end
            end

            # @api private
            def self.wait(thread, timeout_ms)
              return [thread.value, false] if thread.join(timeout_ms / 1000.0)

              kill_group(thread.pid, 'TERM')
              kill_group(thread.pid, 'KILL') unless thread.join(GRACE)
              [thread.value, true]
            end

            # @api private
            def self.kill_group(pid, signal)
              Process.kill(signal, -pid)
            rescue Errno::ESRCH, Errno::EPERM
              nil
            end

            # @api private
            def self.finish(status, timed_out, out, err, started)
              code = status.exitstatus || (status.termsig ? 128 + status.termsig : -1)
              Result.new(exit_code: timed_out ? -1 : code, stdout: out.to_s, stderr: err.to_s, timed_out: timed_out,
                         duration_ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round,
                         stdout_omitted: out.omitted, stderr_omitted: err.omitted)
            end
          end
        end
      end
    end
  end
end

require_relative 'sandbox_backends'

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
