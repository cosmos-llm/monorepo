# frozen_string_literal: true

require 'fileutils'
require 'cosmos/llm/virtual_filesystem'

module Cosmos
  module Llm
    module Memory
      # The files a {MarkdownStore} keeps: one flat folder (the Rust
      # +FileSet+ trait). Names are plain file names (+MEMORY.md+,
      # +user_role.md+, +.config.json+), never paths. A file set answers:
      #
      #   read(name)         the text, or nil when the file does not exist
      #   write(name, text)  creates or replaces it; a reader sees the old or the new text
      #   remove(name)       true when a file was deleted
      #   list               the names of the files in the folder
      #
      # {DirFiles} and {VfsFiles} implement it.

      # A folder on disk. A missing folder reads as empty and is created on
      # the first write. Writes go to a temporary file that is renamed into
      # place. Symbolic links are not listed, as in Rust.
      class DirFiles
        # @return [String]
        attr_reader :root

        # @param root [String, Pathname]
        def initialize(root)
          @root = root.to_s
        end

        # @param name [String]
        # @return [String, nil]
        # @raise [IoError] when it exists but cannot be read, or is not UTF-8
        def read(name)
          text = File.read(path(name), mode: 'rb').force_encoding(Encoding::UTF_8)
          raise IoError.new(path(name), 'stream did not contain valid UTF-8') unless text.valid_encoding?

          text
        rescue Errno::ENOENT
          nil
        rescue SystemCallError => e
          raise IoError.new(path(name), e.message)
        end

        # @param name [String]
        # @param text [String]
        # @return [void]
        # @raise [IoError]
        def write(name, text)
          begin
            FileUtils.mkdir_p(@root)
          rescue SystemCallError => e
            raise IoError.new(@root, e.message)
          end
          tmp = path(".#{name}.tmp")
          begin
            File.open(tmp, 'wb') do |f|
              f.write(text)
              f.fsync
            end
            File.rename(tmp, path(name))
          rescue SystemCallError => e
            FileUtils.rm_f(tmp)
            raise IoError.new(path(name), e.message)
          end
          nil
        end

        # @param name [String]
        # @return [Boolean]
        # @raise [IoError]
        def remove(name)
          File.delete(path(name))
          true
        rescue Errno::ENOENT
          false
        rescue SystemCallError => e
          raise IoError.new(path(name), e.message)
        end

        # @return [Array<String>]
        # @raise [IoError]
        def list
          Dir.children(@root).select do |name|
            name.dup.force_encoding(Encoding::UTF_8).valid_encoding? && File.lstat(path(name)).file?
          end
        rescue Errno::ENOENT
          []
        rescue SystemCallError => e
          raise IoError.new(@root, e.message)
        end

        private

        def path(name) = File.join(@root, name)
      end

      # A folder in a +Cosmos::Llm::VirtualFilesystem+ store.
      class VfsFiles
        # @return [Cosmos::Llm::VirtualFilesystem::Store]
        attr_reader :store

        # @return [String] the folder, +""+ for the root
        attr_reader :dir

        # @param store [Cosmos::Llm::VirtualFilesystem::Store, Cosmos::Llm::VirtualFilesystem::Filesystem]
        #   a store, or a tree to wrap in a +Store::Memory+
        # @param dir [String] the folder, e.g. +"memory"+, or +""+ for the root
        def initialize(store = VirtualFilesystem::Store::Memory.new, dir = '')
          @store = store.is_a?(VirtualFilesystem::Store) ? store : VirtualFilesystem::Store::Memory.new(store)
          @dir = dir.to_s.gsub(%r{\A/+|/+\z}, '')
        end

        # @return [Cosmos::Llm::VirtualFilesystem::Filesystem, nil] the tree, for a memory store
        def filesystem = @store.respond_to?(:filesystem) ? @store.filesystem : nil

        # @param name [String]
        # @return [String, nil]
        def read(name)
          @store.read(path(name)).to_s
        rescue VirtualFilesystem::FileNotFoundError
          nil
        end

        # @param name [String]
        # @param text [String]
        # @return [void]
        # @raise [VfsError]
        def write(name, text)
          @store.write(path(name), text)
          nil
        rescue VirtualFilesystem::Error => e
          raise VfsError, e.message
        end

        # @param name [String]
        # @return [Boolean]
        def remove(name) = @store.delete(path(name))

        # @return [Array<String>]
        def list
          prefix = @dir.empty? ? '' : "#{@dir}/"
          @store.list.filter_map do |p|
            next unless p.start_with?(prefix)

            rest = p.delete_prefix(prefix)
            rest unless rest.include?('/')
          end
        end

        private

        def path(name) = @dir.empty? ? name : "#{@dir}/#{name}"
      end
    end
  end
end
