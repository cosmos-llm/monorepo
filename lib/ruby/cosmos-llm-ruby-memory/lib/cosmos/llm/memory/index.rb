# frozen_string_literal: true

module Cosmos
  module Llm
    module Memory
      # The text a new index starts with.
      DEFAULT_INDEX = "# Memory\n\n" \
                      "Each line below links a fact file in this folder. Delete a line to stop the\n" \
                      "fact being used; the file stays, so pasting the line back turns it on again.\n\n"

      # +MEMORY.md+ parsed: the active entries, in index order (the Rust
      # +MemoryIndex+).
      #
      # A line +- [Name](id.md) — description+ makes +id+ active. Delete the
      # line and the fact stops being rendered, but its file stays, so
      # pasting the line back turns it on again. Everything else in the file
      # (headings, prose, blank lines) is the user's and is kept as written.
      #
      # Serde shape: +{"active": ["feedback_tabs", "user_role"]}+.
      #
      # @example
      #   text = "# Memory\n\n- [Tabs](feedback_tabs.md) — indent with tabs\n* [Role](./user_role.md)\n"
      #   Cosmos::Llm::Memory::MemoryIndex.parse(text).active # => ["feedback_tabs", "user_role"]
      MemoryIndex = Data.define(:active) do
        # Ids keep their first occurrence and drop repeats.
        def initialize(active: [])
          super(active: active.map { |id| id.to_s.freeze }.uniq.freeze)
        end

        # @param id [String]
        # @return [Boolean]
        def active?(id) = active.include?(id)

        # Parses index text. Lines that are not links to a valid +<id>.md+ in
        # the same folder are ignored.
        #
        # @param text [String]
        # @return [MemoryIndex]
        def self.parse(text)
          new(active: Text.lines(text).filter_map { |line| Index.link_id(line) })
        end

        # @return [Hash] the Rust serde shape
        def to_h = { 'active' => active.dup }

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)

        # @param hash [Hash]
        # @return [MemoryIndex]
        def self.from_h(hash) = new(active: hash.transform_keys(&:to_s).fetch('active', []))
      end

      # Editing index text: the link pattern, and the line-level upsert and
      # remove that {MarkdownStore} uses.
      #
      # @api private
      module Index
        LINK = /\A\p{White_Space}*[-*+]\p{White_Space}+\[[^\]]*\]\(<?([^)\p{White_Space}>]+)>?\)/

        module_function

        # @param line [String]
        # @return [String, nil] the id the line links to, if it is an index link
        def link_id(line)
          m = LINK.match(line)
          return nil unless m

          target = m[1].delete_prefix('./')
          return nil if target == INDEX_FILE
          return nil unless target.end_with?('.md')

          id = target.delete_suffix('.md')
          Memory.valid_id?(id) ? id : nil
        end

        # @return [String] the link line for an entry
        def line_for(id, name, description)
          name = Text.trim(name.tr("\n\r", '  ').tr(']', ')'))
          desc = Text.trim(description.tr("\n\r", '  '))
          desc.empty? ? "- [#{name}](#{id}.md)" : "- [#{name}](#{id}.md) — #{desc}"
        end

        # @return [String] +text+ with the line for +id+ replaced by +line+, or +line+ appended
        def upsert(text, id, line)
          lines = Text.lines(text)
          at = lines.index { |l| link_id(l) == id }
          if at
            lines[at] = line
            seen = false
            lines = lines.select do |l|
              next true unless link_id(l) == id

              keep = !seen
              seen = true
              keep
            end
          else
            lines << line
          end
          "#{lines.join("\n")}\n"
        end

        # @return [String] +text+ without any line linking +id+
        def remove(text, id)
          out = Text.lines(text).reject { |l| link_id(l) == id }.join("\n")
          out.empty? ? out : "#{out}\n"
        end
      end
    end
  end
end
