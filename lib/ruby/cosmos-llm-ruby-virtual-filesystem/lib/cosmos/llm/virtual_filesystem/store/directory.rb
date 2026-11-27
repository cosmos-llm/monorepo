# frozen_string_literal: true

require 'fileutils'
require 'monitor'
require 'securerandom'

module Cosmos
  module Llm
    module VirtualFilesystem
      module Store
        # A {Store} over a directory on disk.
        #
        # Every path stays inside the root: +..+ cannot climb out of it, and
        # symlinks are never followed (a path through one is refused, and
        # {#list} skips them). Hidden files and directories (a segment
        # starting with +.+) are skipped and refused unless +hidden: true+,
        # which keeps +.git+ out of listings.
        #
        # Writes are atomic: the content goes to a temporary file in the same
        # directory, which is then renamed over the target, keeping an
        # existing file's permissions. The lock in {#synchronize} is
        # per-process only.
        #
        # @example
        #   store = Store::Directory.new('/srv/workspace')
        #   store.write('notes/todo.md', "- ship it\n")
        #   store.read('notes/todo.md') # => "- ship it\n"
        #   store.read('../etc/passwd') # raises InvalidPathError
        class Directory
          include Store

          # @return [String] the root's real path
          attr_reader :root

          # @param root [String] an existing directory
          # @param hidden [Boolean] whether dotfiles are listed and allowed
          # @raise [FileNotFoundError] when +root+ is not a directory
          def initialize(root, hidden: false)
            raise FileNotFoundError, "No such directory: #{root}" unless File.directory?(root)

            @root = File.realpath(root)
            @hidden = hidden
            @lock = Monitor.new
          end

          # @return [Array<String>] every regular file's root-relative path, sorted
          def list
            walk('').sort
          end

          # @param path [String]
          # @return [String] the content, UTF-8 when it is valid UTF-8 and
          #   binary otherwise
          # @raise [FileNotFoundError]
          # @raise [InvalidPathError] for a path outside the root, through a
          #   symlink, or hidden
          def read(path)
            absolute = resolve(path)
            raise FileNotFoundError, "No such file: #{path}" unless File.file?(absolute)

            content = File.binread(absolute)
            utf8 = content.dup.force_encoding(Encoding::UTF_8)
            utf8.valid_encoding? ? utf8 : content
          end

          # Writes atomically, creating parent directories.
          #
          # @param path [String]
          # @param content [String]
          # @return [VirtualFile] the file written
          def write(path, content)
            absolute = resolve(path)
            raise InvalidPathError, "Is a directory: #{path}" if File.directory?(absolute)

            synchronize do
              FileUtils.mkdir_p(File.dirname(absolute))
              atomic_write(absolute, content.to_s)
            end
            VirtualFile.new(File.basename(absolute), content)
          end

          # @param path [String]
          # @return [Boolean] whether a file was removed
          def delete(path)
            absolute = resolve(path)
            synchronize do
              next false unless File.file?(absolute)

              File.delete(absolute)
              true
            end
          end

          private

          # The absolute path for +path+, checked segment by segment.
          def resolve(path)
            relative = Store.normalize_path(path)
            current = @root
            relative.split('/').each do |segment|
              raise InvalidPathError, "Hidden paths are not allowed: #{path}" if hidden?(segment)

              current = File.join(current, segment)
              raise InvalidPathError, "Symlinks are not followed: #{path}" if File.symlink?(current)
            end
            current
          end

          def hidden?(segment)
            !@hidden && segment.start_with?('.')
          end

          def walk(relative)
            dir = relative.empty? ? @root : File.join(@root, relative)
            Dir.children(dir).flat_map do |name|
              next [] if hidden?(name)

              child = relative.empty? ? name : "#{relative}/#{name}"
              stat = File.lstat(File.join(@root, child))
              if stat.directory? then walk(child)
              elsif stat.file? then [child]
              else []
              end
            end
          end

          def atomic_write(absolute, content)
            temp = File.join(File.dirname(absolute), ".#{File.basename(absolute)}.#{SecureRandom.hex(6)}.tmp")
            File.binwrite(temp, content)
            File.chmod(File.stat(absolute).mode & 0o7777, temp) if File.file?(absolute)
            File.rename(temp, absolute)
          ensure
            FileUtils.rm_f(temp) if temp
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
