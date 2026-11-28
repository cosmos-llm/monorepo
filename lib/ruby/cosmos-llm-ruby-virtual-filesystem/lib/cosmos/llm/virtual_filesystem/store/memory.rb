# frozen_string_literal: true

require 'monitor'

module Cosmos
  module Llm
    module VirtualFilesystem
      module Store
        # A {Store} over an in-memory {Filesystem}. The tree itself is never
        # changed: each write builds a new tree ({TreeEdits#with_file}) and
        # swaps it into this handle, so a {#filesystem} snapshot taken
        # earlier stays as it was.
        #
        # The store starts from the tree passed in and never changes it: the
        # store's writes do not show up in it, so read the current state with
        # {#filesystem}. Until the first write the store reads that tree
        # directly; after it, the store's tree shares the untouched subtrees
        # with it, so build the tree fully before handing it over (or pass
        # +fs.deep_copy+).
        #
        # @example
        #   fs = Filesystem.new('/') { file 'a.txt', content: 'one' }
        #   store = Store::Memory.new(fs)
        #   store.write('a.txt', 'two')
        #   fs.find_file('a.txt').content               # => "one"
        #   store.filesystem.find_file('a.txt').content # => "two"
        class Memory
          include Store

          # @param filesystem [Filesystem] the starting tree (default: empty);
          #   any object answering +find_file+ and +all_files+ works for reading
          def initialize(filesystem = Filesystem.new('/'))
            @root = filesystem
            @lock = Monitor.new
          end

          # The current tree. Later writes do not change it.
          #
          # @return [Filesystem]
          def filesystem
            synchronize { @root }
          end

          # @return [Array<String>] every file's root-relative path
          def list
            entries.map { |entry| entry[:path] }
          end

          # Every file as +{ path:, file: }+ with root-relative paths. A
          # wrapped object without {Filesystem#relative_files} is asked for
          # +all_files+, whose paths are used as they are.
          #
          # @return [Array<Hash>]
          def entries
            root = filesystem
            root.respond_to?(:relative_files) ? root.relative_files : root.all_files
          end

          # @param path [String]
          # @return [VirtualFile, nil]
          def find(path)
            filesystem.find_file(Store.normalize_path(path))
          end

          # @param path [String]
          # @return [String] the content ('' for a file whose content is nil)
          # @raise [FileNotFoundError]
          def read(path)
            file = find(path)
            raise FileNotFoundError, "No such file: #{path}" unless file

            file.content.to_s
          end

          # Creates or replaces a file. An existing file keeps its attributes
          # unless +attributes+ is given.
          #
          # @param path [String]
          # @param content [String]
          # @param attributes [Hash, nil]
          # @return [VirtualFile] the file written
          def write(path, content, attributes: nil)
            normalized = Store.normalize_path(path)
            synchronize do
              @root = @root.with_file(normalized, content, attributes: attributes)
              @root.find_file(normalized)
            end
          end

          # @param path [String]
          # @return [Boolean] whether a file was removed
          def delete(path)
            normalized = Store.normalize_path(path)
            synchronize do
              existed = !@root.find_file(normalized).nil?
              @root = @root.without_file(normalized)
              existed
            end
          end

          # Writes every change into one new tree and swaps it in, so either
          # all of them land or (when a path is invalid) none do.
          #
          # @param changes [Hash{String => String}] path => content
          # @return [Array<String>] the normalized paths written
          def write_all(changes)
            normalized = changes.to_h { |path, content| [Store.normalize_path(path), content] }
            synchronize do
              @root = normalized.reduce(@root) { |root, (path, content)| root.with_file(path, content) }
              normalized.keys
            end
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
