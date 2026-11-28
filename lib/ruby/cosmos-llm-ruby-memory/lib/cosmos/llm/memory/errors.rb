# frozen_string_literal: true

module Cosmos
  module Llm
    module Memory
      # Base class for the errors a memory store raises (the Rust
      # +MemoryError+).
      class Error < StandardError; end

      # An id that could name a file outside the memory folder, or the index.
      class InvalidIdError < Error
        # @return [String]
        attr_reader :id

        # @param id [String]
        def initialize(id)
          @id = id
          super("invalid memory id '#{id}'")
        end
      end

      # No entry has this id.
      class NotFoundError < Error
        # @return [String]
        attr_reader :id

        # @param id [String]
        def initialize(id)
          @id = id
          super("no memory entry '#{id}'")
        end
      end

      # An entry file exists but does not parse.
      class UnreadableError < Error
        # @return [String] the entry
        attr_reader :id
        # @return [String] why it was rejected
        attr_reader :reason

        # @param id [String]
        # @param reason [String]
        def initialize(id, reason)
          @id = id
          @reason = reason
          super("#{id}.md: #{reason}")
        end
      end

      # Reading or writing a file failed.
      class IoError < Error
        # @return [String] the file
        attr_reader :path

        # @param path [String]
        # @param cause_message [String]
        def initialize(path, cause_message)
          @path = path
          super("#{path}: #{cause_message}")
        end
      end

      # The virtual filesystem refused a write.
      class VfsError < Error
        # @param message [String]
        def initialize(message)
          super("virtual filesystem: #{message}")
        end
      end

      # +.config.json+ is not a valid {MemoryConfig}.
      class ConfigError < Error
        # @param message [String]
        def initialize(message)
          super("invalid memory config: #{message}")
        end
      end

      # Entry text that {MemoryEntry.from_markdown} refuses: an unknown
      # +type+ or +source+. Readers skip such an entry with a warning.
      class InvalidEntryError < Error; end
    end
  end
end
