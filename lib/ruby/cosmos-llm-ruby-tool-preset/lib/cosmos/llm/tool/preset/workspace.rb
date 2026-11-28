# frozen_string_literal: true

require 'digest'
require 'json'
require 'cosmos/llm/virtual_filesystem'
require_relative 'file_tracker'
require_relative 'workspace_writes'

module Cosmos
  module Llm
    module Tool
      module Preset
        # What the file presets share: a {VirtualFilesystem::Store} they read
        # and write, a {FileTracker} for the read-before-write guard, and the
        # limits for spilling large results.
        #
        # Every preset takes a workspace, a store or a {VirtualFilesystem::Filesystem}.
        # {Workspace.for} gives the same workspace back for the same object,
        # so +Preset.read(fs)+ and +Preset.edit(fs)+ share read stamps and see
        # each other's writes. Build one with {Preset.workspace} to set the
        # limits or to keep two agents' read stamps apart.
        #
        # A workspace also answers +find_file+ and +all_files+, so the presets
        # written against a {VirtualFilesystem::Filesystem} (+diff+, +jq+,
        # +patch+, +exec+) work with one too, and see the store's writes.
        #
        # == Spilling
        #
        # A result whose JSON is longer than +inline_limit+ characters is
        # written to +results/<tool>-<digest>.json+ (pretty-printed, so it
        # pages by line) and the model gets a preview of the first
        # +preview_chars+ characters and the path. +read+ pages through it;
        # +list+, +glob+ and +grep+ skip the results directory unless their
        # pattern starts with it. +spill_store+ puts the results somewhere
        # other than the workspace's own store (an in-memory store is the
        # default for a {VirtualFilesystem::Store::Directory}, so spills never
        # land in the working tree); +read+ still finds them.
        #
        # @example
        #   ws = Preset.workspace(fs, inline_limit: 20_000)
        #   tools = [Preset.read(ws), Preset.edit(ws), Preset.grep(ws)]
        #   ws.filesystem # the tree after the model's edits
        class Workspace
          include WorkspaceWrites

          # Results longer than this many characters of JSON are spilled.
          DEFAULT_INLINE_LIMIT = 10_000
          # How much of a spilled result the model sees.
          DEFAULT_PREVIEW_CHARS = 2_000
          # The most characters one +read+ page returns.
          DEFAULT_PAGE_CHARS = 20_000
          # Where spilled results go.
          DEFAULT_SPILL_DIR = 'results'

          @cache = ObjectSpace::WeakMap.new
          @cache_lock = Mutex.new

          class << self
            # The workspace for +object+: a workspace as it is; for anything
            # else the one built for that same object earlier, or a new one.
            #
            # @param object [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
            # @return [Workspace]
            def for(object)
              return object if object.is_a?(Workspace)

              @cache_lock.synchronize { @cache[object] ||= new(object) }
            end
          end

          # @return [VirtualFilesystem::Store]
          attr_reader :store
          # @return [FileTracker]
          attr_reader :tracker
          # @return [VirtualFilesystem::Store] where spilled results are written
          attr_reader :spill_store
          # @return [String]
          attr_reader :spill_dir
          # @return [Integer, nil] nil turns spilling off
          attr_reader :inline_limit
          # @return [Integer]
          attr_reader :preview_chars
          # @return [Integer, nil] nil lets a page be any size
          attr_reader :page_chars

          # @param source [VirtualFilesystem::Store, VirtualFilesystem::Filesystem, String]
          #   coerced with {VirtualFilesystem::Store.coerce}
          # @param tracker [FileTracker]
          # @param inline_limit [Integer, nil]
          # @param preview_chars [Integer]
          # @param page_chars [Integer, nil]
          # @param spill_dir [String]
          # @param spill_store [VirtualFilesystem::Store, nil]
          def initialize(source = VirtualFilesystem::Store::Memory.new, tracker: FileTracker.new, # rubocop:disable Metrics/ParameterLists
                         inline_limit: DEFAULT_INLINE_LIMIT, preview_chars: DEFAULT_PREVIEW_CHARS,
                         page_chars: DEFAULT_PAGE_CHARS, spill_dir: DEFAULT_SPILL_DIR, spill_store: nil)
            @store = VirtualFilesystem::Store.coerce(source)
            @tracker = tracker
            @inline_limit = inline_limit
            @preview_chars = preview_chars
            @page_chars = page_chars
            @spill_dir = VirtualFilesystem::Store.normalize_path(spill_dir)
            @spill_store = spill_store || default_spill_store
            @write_log = WorkspaceWrites::Log.new
          end

          # The current tree, for a store that keeps one in memory.
          #
          # @return [VirtualFilesystem::Filesystem, nil]
          def filesystem
            store.respond_to?(:filesystem) ? store.filesystem : nil
          end

          # The file at +path+, looking in {#spill_store} for a spilled result.
          #
          # @param path [String]
          # @return [VirtualFilesystem::VirtualFile, nil]
          def find(path)
            store_for(path).find(path)
          end
          alias find_file find

          # Every file as +{ path:, file: }+, without spilled results unless
          # +pattern+ starts with the results directory.
          #
          # @param pattern [String, nil] the caller's path pattern
          # @return [Array<Hash>]
          def entries(pattern = nil)
            return store.entries if spill_pattern?(pattern) && spill_store.equal?(store)

            own = store.entries.reject { |entry| spill_path?(entry[:path]) }
            spill_pattern?(pattern) ? own + spill_store.entries : own
          end

          # Every file, as {VirtualFilesystem::Filesystem#all_files} would
          # list them (paths relative to the root, without spilled results).
          #
          # @return [Array<Hash>]
          def all_files
            entries
          end

          # Records that the model has seen +content+ at +path+.
          #
          # @param path [String]
          # @param content [String]
          # @return [void]
          def record_read(path, content)
            tracker.record(path, VirtualFilesystem::Store.digest_of(content))
          end

          # Why the model may not overwrite +file+ at +path+ now, as a message
          # it can act on, or nil when it may. A file that does not exist
          # needs no read.
          #
          # @param path [String]
          # @param file [VirtualFilesystem::VirtualFile, nil] the file as it is now
          # @return [String, nil]
          def stale_message(path, file)
            return nil if file.nil?

            case tracker.check(path, VirtualFilesystem::Store.digest_of(file.content))
            when :unread then "#{path} has not been read yet. Read it with the read tool before changing it."
            when :stale then "#{path} changed since you last read it. Read it again before changing it."
            end
          end

          # Writes files to the store, all or nothing, records the new
          # content as seen, and logs the paths as written ({#run_writes}).
          #
          # @param changes [Hash{String => String}] path => content
          # @return [void]
          def write_all(changes)
            store.write_all(changes)
            changes.each { |path, content| record_read(path, content) }
            note_writes(changes.keys)
          end

          # +result+, or a short stand-in when its JSON is over
          # {#inline_limit}: the full result goes to the results directory.
          # Failed results and non-Hash results are returned as they are.
          #
          # @param tool [Symbol, String] the tool's name, used in the file name
          # @param result [Object]
          # @return [Object]
          def deliver(tool, result)
            return result unless inline_limit && result.is_a?(Hash) && result[:success] != false

            json = JSON.generate(result)
            json.length > inline_limit ? spill(tool, result, json) : result
          rescue JSON::GeneratorError, Encoding::UndefinedConversionError
            result
          end

          # Whether +path+ is inside the results directory.
          #
          # @param path [String]
          # @return [Boolean]
          def spill_path?(path)
            path.to_s.delete_prefix('/').start_with?("#{spill_dir}/")
          end

          private

          def store_for(path)
            spill_path?(path) ? spill_store : store
          end

          def spill_pattern?(pattern)
            !pattern.nil? && spill_path?(pattern)
          end

          def default_spill_store
            store.is_a?(VirtualFilesystem::Store::Directory) ? VirtualFilesystem::Store::Memory.new : store
          end

          def spill(tool, result, json)
            body = JSON.pretty_generate(result)
            path = "#{spill_dir}/#{tool}-#{Digest::SHA256.hexdigest(body)[0, 12]}.json"
            spill_store.write(path, body)
            spilled(path, body, json)
          rescue StandardError => e
            { success: true, truncated: true, preview: json[0, preview_chars],
              message: "The result was #{json.length} characters and could not be saved (#{e.message}); " \
                       'only the start is shown. Narrow the request to see the rest.' }
          end

          def spilled(path, body, json)
            { success: true, spilled: true, path: path, size: body.bytesize, lines: body.lines.size,
              preview: json[0, preview_chars],
              message: "The result was #{json.length} characters, over the #{inline_limit}-character inline " \
                       "limit, so it was saved to #{path} (#{body.lines.size} lines of JSON). The preview " \
                       'is its first characters. Page through it with read (offset and limit) or search it ' \
                       "with grep (file_pattern: \"#{path}\")." }
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
