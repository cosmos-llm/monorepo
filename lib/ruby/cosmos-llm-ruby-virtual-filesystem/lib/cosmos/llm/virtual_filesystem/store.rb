# frozen_string_literal: true

require 'digest'
require 'monitor'

module Cosmos
  module Llm
    module VirtualFilesystem
      # A mutable file store that tools read from and write to. This is the
      # Ruby side of the Rust +ToolFs+ trait (+cosmos-llm-tool/src/fs.rs+).
      #
      # A store holds files under root-relative paths such as +'src/a.rb'+.
      # An implementation provides four methods:
      #
      #   list                  every file's path, sorted
      #   read(path)            the content (raises FileNotFoundError)
      #   write(path, content)  creates or replaces the file
      #   delete(path)          true when a file was removed
      #
      # This module, when included, supplies the rest from those: {#digest},
      # {#find}, {#exist?}, {#entries}, an all-or-nothing {#write_all} and a
      # reentrant {#synchronize} that tools hold around a check-then-write.
      #
      # Implementations: {Store::Memory} (a {Filesystem} in a mutable handle)
      # and {Store::Directory} (a directory on disk).
      #
      # @example
      #   store = Store::Memory.new(Filesystem.new('/') { file 'a.txt', content: 'hi' })
      #   store.write('src/b.txt', 'there')
      #   store.list            # => ["a.txt", "src/b.txt"]
      #   store.digest('a.txt') # => "sha256:8f43..."
      module Store
        # Normalizes a path to the root-relative form stores use: no leading
        # +/+, no empty, +.+ or +..+ segments.
        #
        # @param path [String]
        # @return [String]
        # @raise [InvalidPathError] when the path is empty, holds a null byte
        #   or climbs above the root
        def self.normalize_path(path)
          raise InvalidPathError, 'Path must be a non-empty String' unless path.is_a?(String) && !path.empty?
          raise InvalidPathError, 'Path cannot contain null bytes' if path.include?("\x00")

          parts = path.split('/').each_with_object([]) { |part, acc| push_segment(acc, part, path) }
          raise InvalidPathError, "Path names the root, not a file: #{path}" if parts.empty?

          parts.join('/')
        end

        # @api private
        def self.push_segment(parts, segment, path)
          case segment
          when '', '.' then nil
          when '..'
            raise InvalidPathError, "Path escapes the root: #{path}" if parts.empty?

            parts.pop
          else parts << segment
          end
        end
        private_class_method :push_segment

        # The digest stores report for some content: +"sha256:<hex>"+.
        #
        # @param content [String, nil] nil is digested as the empty string
        # @return [String]
        def self.digest_of(content)
          "sha256:#{Digest::SHA256.hexdigest(content.to_s)}"
        end

        # A store for +object+: a store as it is, a directory path wrapped in
        # a {Directory} store, and anything else (a {Filesystem}, or an object
        # answering +find_file+ and +all_files+) wrapped in a {Memory} store.
        #
        # @param object [Store, Filesystem, String, Pathname]
        # @return [Store]
        def self.coerce(object)
          return object if object.is_a?(Store)
          return Directory.new(object.to_s) if object.is_a?(String) || object.respond_to?(:to_path)

          Memory.new(object)
        end

        # The content's digest, or nil when there is no such file. Two reads
        # of unchanged content give the same digest.
        #
        # @param path [String]
        # @return [String, nil]
        def digest(path)
          Store.digest_of(read(path))
        rescue FileNotFoundError
          nil
        end

        # The file at +path+ as a {VirtualFile}, or nil.
        #
        # @param path [String]
        # @return [VirtualFile, nil]
        def find(path)
          VirtualFile.new(File.basename(Store.normalize_path(path)), read(path))
        rescue FileNotFoundError
          nil
        end

        # @param path [String]
        # @return [Boolean]
        def exist?(path)
          !find(path).nil?
        end

        # Every file as +{ path:, file: }+, the shape {Filesystem#relative_files}
        # returns.
        #
        # @return [Array<Hash>]
        def entries
          list.filter_map do |path|
            file = find(path)
            file && { path: path, file: file }
          end
        end

        # Writes several files at once, all or nothing: when one write fails,
        # the files already written are put back (or removed) and the error
        # is raised. Implementations that can swap the whole state at once
        # override this.
        #
        # @param changes [Hash{String => String}] path => content
        # @return [Array<String>] the normalized paths written
        def write_all(changes)
          synchronize do
            before = changes.to_h { |path, _| [path, find(path)] }
            written = []
            changes.each { |path, content| written << write(path, content).then { path } }
            written.map { |path| Store.normalize_path(path) }
          rescue StandardError
            written&.each { |path| restore(path, before[path]) }
            raise
          end
        end

        # Runs the block holding this store's lock. Reentrant.
        #
        # @yield
        # @return [Object] the block's value
        def synchronize(&block)
          (@lock ||= Monitor.new).synchronize(&block)
        end

        private

        # Puts back a file as it was before {#write_all}: rewrites it, or
        # removes it when it did not exist.
        # @api private
        def restore(path, file)
          file.nil? ? delete(path) : write(path, file.content.to_s)
        end
      end
    end
  end
end

require 'cosmos/llm/virtual_filesystem/store/memory'
require 'cosmos/llm/virtual_filesystem/store/directory'

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
