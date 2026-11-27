# frozen_string_literal: true

module Cosmos
  module Llm
    module VirtualFilesystem
      # Persistent updates for {Filesystem}: each returns a new tree and
      # leaves the receiver unchanged, sharing the subtrees it did not touch.
      # {Store::Memory} keeps the current tree in a mutable handle and swaps
      # in the result of these.
      #
      # @example
      #   fs = Filesystem.new('/') { file 'a.txt', content: 'one' }
      #   fs2 = fs.with_file('src/b.txt', 'two')
      #   fs.find_file('src/b.txt')  # => nil
      #   fs2.find_file('src/b.txt').content  # => "two"
      module TreeEdits
        # A copy of this tree with the file at +path+ set to +content+,
        # creating directories as needed. The receiver is not changed;
        # untouched subtrees are shared with the copy. An existing file keeps
        # its attributes unless +attributes+ is given.
        #
        # @param path [String] a path relative to this node, such as +'src/a.rb'+
        # @param content [String, nil]
        # @param attributes [Hash, nil] replaces the file's attributes when given
        # @return [Filesystem] the new tree
        # @raise [InvalidPathError] if the path is empty
        def with_file(path, content, attributes: nil)
          head, rest = split_path(path)
          return with_own_file(head, content, attributes) if rest.nil?

          dir = @children.find { |c| c.name == head } || Filesystem.new(head)
          replace_child(head, dir.with_file(rest, content, attributes: attributes))
        end

        # A copy of this tree without the file at +path+. Directories left
        # empty are kept. Returns the receiver when there is no such file.
        #
        # @param path [String] a path relative to this node
        # @return [Filesystem]
        def without_file(path)
          head, rest = split_path(path)
          if rest.nil?
            return self unless @files.any? { |f| f.name == head }

            return copy(files: @files.reject { |f| f.name == head })
          end

          dir = @children.find { |c| c.name == head }
          dir ? replace_child(head, dir.without_file(rest)) : self
        end

        # A copy of the whole tree that shares nothing mutable with the
        # receiver, so later DSL calls on either side do not reach the other.
        # Files are frozen and are shared.
        #
        # @return [Filesystem]
        def deep_copy
          Filesystem.new(@name).assign(files: @files.dup, children: @children.map(&:deep_copy),
                                       attributes: @attributes.dup)
        end

        protected

        # Sets the node's contents in place; only used on a fresh copy.
        # @api private
        def assign(files:, children:, attributes:)
          @files = files
          @children = children
          @attributes = attributes
          self
        end

        private

        # @api private
        def split_path(path)
          parts = path.to_s.split('/').reject(&:empty?)
          raise InvalidPathError, 'Path cannot be empty' if parts.empty?

          [parts.first, parts.length > 1 ? parts[1..].join('/') : nil]
        end

        # @api private
        def with_own_file(name, content, attributes)
          index = @files.index { |f| f.name == name }
          attributes ||= index ? @files[index].attributes : {}
          files = @files.dup
          files[index || files.length] = VirtualFile.new(name, content, attributes)
          copy(files: files)
        end

        # @api private
        def replace_child(name, dir)
          index = @children.index { |c| c.name == name }
          return copy(children: @children + [dir]) if index.nil?

          children = @children.dup
          children[index] = dir
          copy(children: children)
        end

        # @api private
        def copy(files: @files.dup, children: @children.dup)
          Filesystem.new(@name).assign(files: files, children: children, attributes: @attributes)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
