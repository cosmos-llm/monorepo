# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'
require_relative 'sandbox_policy'
require_relative 'sandbox'
require_relative 'workspace'

module Cosmos
  module Llm
    module Tool
      module Preset
        # The run directory of an +exec+ tool, tied to its {Workspace}.
        #
        # Created on the first call and removed when the process exits. Before
        # each command the workspace's changed files are written into it
        # (and files the workspace no longer has are removed); after it, the
        # directory is compared with how it was ({RunChanges}), and the
        # differences are applied to the workspace's store and reported.
        class ExecContainer
          # @return [Workspace]
          attr_reader :workspace
          # @return [#run]
          attr_reader :backend

          # @param source [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
          # @param backend [#run]
          # @param apply_changes [Boolean]
          def initialize(source, backend: Sandbox.default, apply_changes: true)
            @workspace = Workspace.for(source)
            @backend = backend
            @apply_changes = apply_changes
            @synced = {}
            @mutex = Mutex.new
          end

          # Runs +command+ under +policy+.
          #
          # @param command [String]
          # @param timeout [Numeric, nil] seconds; at most the policy's limit
          # @param policy [SandboxPolicy]
          # @param on_line [#call, nil]
          # @return [Hash] the tool result (+:attachment_files+ holds
          #   +[path, bytes]+ pairs of changed binary files)
          def run(command, timeout = nil, policy: SandboxPolicy.isolated, on_line: nil)
            @mutex.synchronize do
              dir = run_dir
              sync_to_disk(dir)
              before = RunChanges.snapshot(dir)
              result = backend.run(['/bin/sh', '-c', command], policy: policy, dir: dir, timeout_ms: ms(timeout),
                                                               on_line: on_line)
              report(command, policy, result, RunChanges.diff(before, @synced = RunChanges.snapshot(dir)))
            end
          rescue Sandbox::Unsupported => e
            { success: false, error: "#{e.message}. Nothing was run.", command: command, sandbox: policy.name }
          end

          private

          def ms(seconds)
            seconds && (seconds.to_f * 1000).round
          end

          def run_dir
            @run_dir ||= Dir.mktmpdir('cosmos-llm-exec-').tap do |dir|
              at_exit { FileUtils.rm_rf(dir) }
            end
          end

          # Writes what changed in the workspace since the last run, and
          # removes what the workspace no longer has.
          def sync_to_disk(dir)
            current = workspace_files
            current.each { |path, content| write_file(dir, path, content) unless @synced[path] == content }
            (@synced.keys - current.keys).each { |path| FileUtils.rm_f(File.join(dir, path)) }
          end

          def workspace_files
            workspace.all_files.to_h { |e| [e[:path].to_s.delete_prefix('/'), e[:file].content.to_s] }
          end

          def write_file(dir, path, content)
            abs = File.join(dir, path)
            FileUtils.mkdir_p(File.dirname(abs))
            File.binwrite(abs, content)
          end

          def report(command, policy, result, changes)
            applied = @apply_changes ? RunChanges.apply(workspace, changes) : nil
            hash = { success: result.success?, command: command, sandbox: policy.name }
                   .merge(RunChanges.output(result))
                   .merge(fs_changes: changes.map { |c| RunChanges.entry(c, applied) },
                          attachment_files: RunChanges.binaries(changes))
            RunChanges.note_network(hash, policy, result)
          end
        end

        # Comparing a run directory before and after a command, and applying
        # the differences to a {Workspace}. Symlinks and other non-regular
        # files are ignored, so a link to a host file never brings that file
        # into the workspace.
        #
        # @api private
        module RunChanges
          # Files larger than this are reported but not read back.
          MAX_FILE_BYTES = 10 * 1024 * 1024

          module_function

          # The regular files under +dir+: relative path => bytes (or a
          # +[:too_large, size, mtime]+ marker).
          #
          # @param dir [String]
          # @return [Hash{String=>String, Array}]
          def snapshot(dir)
            Dir.glob('**/*', File::FNM_DOTMATCH, base: dir).each_with_object({}) do |rel, files|
              next if rel.split('/').any? { |part| ['.', '..'].include?(part) }

              content = read_regular(File.join(dir, rel))
              files[rel] = content unless content.nil?
            end
          end

          # @api private
          def read_regular(path)
            stat = File.lstat(path)
            return nil unless stat.file?

            stat.size > MAX_FILE_BYTES ? [:too_large, stat.size, stat.mtime.to_f] : File.binread(path)
          rescue SystemCallError
            nil
          end

          # @return [Array<Hash>] +{path:, change:, content:}+ with change
          #   +:created+, +:modified+ or +:deleted+
          def diff(before, after)
            changed = after.filter_map do |path, content|
              if !before.key?(path) then { path: path, content: content, change: :created }
              elsif before[path] != content then { path: path, content: content, change: :modified }
              end
            end
            changed + (before.keys - after.keys).map { |path| { path: path, content: nil, change: :deleted } }
          end

          # Applies text changes and deletions to the store, all or nothing,
          # without touching the read stamps (so the file tools see them as
          # stale). Deleted files lose their stamp.
          #
          # @return [Array<String>] the applied paths
          def apply(workspace, changes)
            store = workspace.store
            writes = text_writes(changes)
            deletes = deleted_paths(changes).select { |path| store.exist?(path) }
            store.synchronize do
              store.write_all(writes) unless writes.empty?
              deletes.each { |path| store.delete(path) }
            end
            settle(workspace, writes.keys, deletes)
            writes.keys + deletes
          end

          # Deleted files lose their stamp; written ones go in the
          # workspace's write log (+Workspace#run_writes+).
          # @api private
          def settle(workspace, written, deletes)
            deletes.each { |path| workspace.tracker.forget(path) }
            workspace.note_writes(written)
          end

          # @api private
          def deleted_paths(changes)
            changes.filter_map { |c| c[:path] if c[:change] == :deleted }
          end

          # +[path, bytes]+ of the binary files a run created or changed.
          def binaries(changes)
            changes.filter_map { |c| [c[:path], c[:content]] if binary?(c[:content]) }
          end

          # @api private
          def text_writes(changes)
            changes.select { |c| text?(c[:content]) }.to_h { |c| [c[:path], Sandbox.scrub(c[:content])] }
          end

          # What the model sees of one change. +applied+ is nil when changes
          # are only reported; the text is included then.
          def entry(change, applied)
            content = change[:content]
            entry = { path: change[:path], change: change[:change] }
            entry[:size] = size_of(content) if content
            entry[:applied] = applied.include?(change[:path]) if applied
            entry[:binary] = true if binary?(content)
            entry[:content] = content if applied.nil? && text?(content)
            entry
          end

          # @api private
          def size_of(content)
            content.is_a?(String) ? content.bytesize : content[1]
          end

          # The output fields of a result.
          def output(result)
            hash = { exit_code: result.exit_code, stdout: result.stdout, stderr: result.stderr,
                     timed_out: result.timed_out, duration_ms: result.duration_ms }
            hash[:stdout_omitted] = result.stdout_omitted if result.stdout_omitted.positive?
            hash[:stderr_omitted] = result.stderr_omitted if result.stderr_omitted.positive?
            hash
          end

          # +hash+ with +network_blocked+ and a note when the command seems to
          # have been refused the network.
          def note_network(hash, policy, result)
            return hash unless Sandbox.network_blocked?(policy, result)

            hash.merge(network_blocked: true,
                       note: "The command looks like it tried the network, which sandbox #{policy.name} does not " \
                             'allow. Do without it, or ask for a sandbox with network access (with a reason) ' \
                             'if one is offered.')
          end

          def text?(content)
            content.is_a?(String) && !content.include?("\0") &&
              content.dup.force_encoding(Encoding::UTF_8).valid_encoding?
          end

          def binary?(content)
            content.is_a?(String) && !text?(content)
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
