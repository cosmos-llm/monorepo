# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Memory
      # The open-design / Claude Code layout: +MEMORY.md+, one +<id>.md+ per
      # entry, and +.config.json+, over any file set ({DirFiles},
      # {VfsFiles}). The Rust +MarkdownStore+; a folder written by either
      # reads the same in the other.
      #
      # @example
      #   store = Cosmos::Llm::Memory::MarkdownStore.in_memory('memory')
      #   e = Cosmos::Llm::Memory::MemoryEntry.create(:feedback, 'Tabs', 'Indent with tabs.')
      #                                       .with_description('indentation')
      #   store.put(e, active: true)
      #   store.render.rendered # => "### Feedback\n- **Tabs** — indentation\n  Indent with tabs."
      #   store.set_active(e.id, false)
      #   store.render          # => nil
      #   store.get(e.id).nil?  # => false
      class MarkdownStore
        include MemoryStore

        # @return [DirFiles, VfsFiles, #read] the files
        attr_reader :files

        # The memory folder at +root+ on disk.
        #
        # @param root [String, Pathname]
        # @return [MarkdownStore]
        def self.dir(root) = new(DirFiles.new(root))

        # The memory folder +dir+ in a virtual filesystem store.
        #
        # @param store [Cosmos::Llm::VirtualFilesystem::Store, Cosmos::Llm::VirtualFilesystem::Filesystem]
        # @param dir [String]
        # @return [MarkdownStore]
        def self.vfs(store, dir = '') = new(VfsFiles.new(store, dir))

        # The memory folder +dir+ in a new, empty virtual filesystem.
        #
        # @param dir [String]
        # @return [MarkdownStore]
        def self.in_memory(dir = '') = new(VfsFiles.new(VirtualFilesystem::Store::Memory.new, dir))

        # @param files [DirFiles, VfsFiles, #read]
        def initialize(files)
          @files = files
        end

        # The store's config, or the default when it has none.
        #
        # @return [MemoryConfig]
        # @raise [ConfigError] when +.config.json+ does not parse
        def config
          text = @files.read(CONFIG_FILE)
          text.nil? ? MemoryConfig.new : MemoryConfig.from_json(text)
        end

        # Writes +.config.json+.
        #
        # @param config [MemoryConfig]
        # @return [void]
        def config=(config)
          @files.write(CONFIG_FILE, "#{JSON.pretty_generate(config.to_h)}\n")
        end
        alias set_config config=

        # Every entry and the index. Unreadable entries and index lines
        # pointing nowhere become warnings.
        #
        # @return [MemorySnapshot]
        def snapshot
          entries = []
          warnings = []
          @files.list.sort.each do |name|
            next if name == INDEX_FILE || name.start_with?('.') || !name.end_with?('.md')

            id = name.delete_suffix('.md')
            unless Memory.valid_id?(id)
              warnings << "#{name}: skipped, not a valid memory id"
              next
            end
            text = @files.read(name)
            next if text.nil?

            begin
              entries << MemoryEntry.from_markdown(id, text)
            rescue InvalidEntryError => e
              warnings << "#{name}: skipped, #{e.message}"
            end
          end
          index = MemoryIndex.parse(@files.read(INDEX_FILE) || '')
          read = entries.to_h { |e| [e.id, true] }
          index.active.each do |id|
            warnings << "#{INDEX_FILE}: links #{id}.md, which was not read" unless read[id]
          end
          MemorySnapshot.new(entries: entries, index: index, warnings: warnings)
        end

        # Writes +entry+, then links it from the index when +active+ and
        # unlinks it otherwise. An existing link line is rewritten with the
        # entry's current name and description. When the entry write fails,
        # the index is untouched.
        #
        # @param entry [MemoryEntry]
        # @param active [Boolean]
        # @return [void]
        # @raise [InvalidIdError] for an id {Memory.valid_id?} rejects
        def put(entry, active: true)
          check(entry.id)
          @files.write(entry.file_name, entry.to_markdown)
          active ? link(entry) : unlink(entry.id)
        end

        # Links or unlinks an existing entry without touching its file.
        #
        # @param id [String]
        # @param active [Boolean]
        # @return [void]
        # @raise [NotFoundError] when linking an entry that does not exist
        # @raise [UnreadableError] when linking an entry that does not parse
        def set_active(id, active)
          check(id)
          return unlink(id) unless active

          text = @files.read("#{id}.md")
          raise NotFoundError, id if text.nil?

          entry = begin
            MemoryEntry.from_markdown(id, text)
          rescue InvalidEntryError => e
            raise UnreadableError.new(id, e.message)
          end
          link(entry)
        end

        # Unlinks the entry, then deletes it.
        #
        # @param id [String]
        # @return [Boolean] whether a file was deleted
        def remove(id)
          check(id)
          unlink(id)
          @files.remove("#{id}.md")
        end

        private

        def check(id)
          raise InvalidIdError, id.to_s unless Memory.valid_id?(id)
        end

        def link(entry)
          current = @files.read(INDEX_FILE)
          line = Index.line_for(entry.id, entry.name, entry.description)
          updated = Index.upsert(current || DEFAULT_INDEX, entry.id, line)
          @files.write(INDEX_FILE, updated) unless current == updated
          nil
        end

        def unlink(id)
          current = @files.read(INDEX_FILE)
          return nil if current.nil?

          updated = Index.remove(current, id)
          @files.write(INDEX_FILE, updated) unless updated == current
          nil
        end
      end
    end
  end
end
