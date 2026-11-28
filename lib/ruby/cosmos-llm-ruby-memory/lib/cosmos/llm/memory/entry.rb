# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # Kinds, sources, ids and the entry IR. See {Cosmos::Llm::Memory}.
    module Memory
      # What a remembered fact is about. The order is the default render
      # order: the profile first, rules last.
      #
      # - +:profile+: structured +- Label: value+ facts about the user, merged by label.
      # - +:user+: who the user is: role, expertise, long-term goals.
      # - +:feedback+: corrections and preferences about how to work.
      # - +:project+: ongoing initiatives, deadlines, the reasons behind decisions.
      # - +:reference+: pointers to external systems: boards, channels, dashboards.
      # - +:rule+: a checkable rule, rendered last as a rubric.
      KINDS = %i[profile user feedback project reference rule].freeze

      # Who wrote an entry.
      SOURCES = %i[heuristic llm manual connector brand annotation].freeze

      # The longest id {Memory.valid_id?} accepts.
      MAX_ID_LEN = 96

      # How many characters of the slugged name {Memory.mint_id} keeps.
      MAX_SLUG_LEN = 48

      # The name of the index file, which is never an entry.
      INDEX_FILE = 'MEMORY.md'

      # @api private
      FNV_OFFSET = 0x811c9dc5
      # @api private
      FNV_PRIME = 0x01000193
      private_constant :FNV_OFFSET, :FNV_PRIME

      class << self
        # The kind named +name+, or nil for an unknown name.
        #
        # @param name [String, Symbol, nil]
        # @return [Symbol, nil]
        # @example
        #   Cosmos::Llm::Memory.kind('feedback') # => :feedback
        #   Cosmos::Llm::Memory.kind('mood')     # => nil
        def kind(name)
          KINDS.find { |k| k.to_s == name.to_s }
        end

        # The source named +name+, or nil for an unknown name.
        #
        # @param name [String, Symbol, nil]
        # @return [Symbol, nil]
        def source(name)
          SOURCES.find { |s| s.to_s == name.to_s }
        end

        # Whether +id+ is usable as an entry id: 1 to {MAX_ID_LEN}
        # characters from +[A-Za-z0-9_-]+, and not the index's stem.
        #
        # Ids end up in file paths, so this is what keeps an id from naming a
        # file outside the memory folder. Hyphens are allowed because Claude
        # Code's memory files use them; {mint_id} never produces one.
        #
        # @param id [String]
        # @return [Boolean]
        # @example
        #   Cosmos::Llm::Memory.valid_id?('prefer-irs-and-trongoscript') # => true
        #   Cosmos::Llm::Memory.valid_id?('../etc/passwd')               # => false
        def valid_id?(id)
          id.is_a?(String) && !id.empty? && id.bytesize <= MAX_ID_LEN && id != 'MEMORY' &&
            id.match?(/\A[A-Za-z0-9_-]+\z/)
        end

        # The id for a new entry: +<kind>_<slug>+.
        #
        # The slug is the lowercased name with every run of characters
        # outside +[a-z0-9]+ replaced by +_+, trimmed of +_+, and cut to
        # {MAX_SLUG_LEN} characters. A name with nothing left (all CJK, say)
        # gets +n+ and the base-36 FNV-1a hash of its UTF-16 code units
        # instead. This is the Rust +mint_id+ and open-design's
        # +deriveMemoryId+, so all three mint the same ids.
        #
        # @param kind [Symbol, String]
        # @param name [String]
        # @return [String]
        # @example
        #   Cosmos::Llm::Memory.mint_id(:user, '  Senior Rust dev! ') # => "user_senior_rust_dev"
        #   Cosmos::Llm::Memory.mint_id(:user, '设计师')              # => "user_n1pj99co"
        def mint_id(kind, name)
          kind = fetch_kind(kind)
          slug = +''
          gap = false
          name.downcase.each_char do |c|
            if c.match?(/[a-z0-9]/)
              slug << '_' if gap && !slug.empty?
              gap = false
              slug << c
            else
              gap = true
            end
          end
          slug = slug[0, MAX_SLUG_LEN]
          return "#{kind}_#{slug}" unless slug.empty?

          "#{kind}_n#{fnv1a_utf16(name).to_s(36)}"
        end

        # FNV-1a over UTF-16 code units, as JavaScript's +charCodeAt+ sees
        # them.
        #
        # @param str [String]
        # @return [Integer] an unsigned 32-bit hash
        def fnv1a_utf16(str)
          str.encode(Encoding::UTF_16LE).unpack('v*').reduce(FNV_OFFSET) do |h, unit|
            ((h ^ unit) * FNV_PRIME) & 0xffffffff
          end
        end

        # @api private
        def fetch_kind(value)
          kind(value) || raise(ArgumentError, "unknown memory kind #{value.inspect}")
        end

        # @api private
        def fetch_source(value)
          return nil if value.nil?

          source(value) || raise(ArgumentError, "unknown memory source #{value.inspect}")
        end
      end

      # One remembered fact (the Rust +MemoryEntry+).
      #
      # On disk it is +<id>.md+: front matter (+name+, +description+,
      # +type+, +source+, +updated_at+) and the body. Front-matter keys this
      # gem does not know are kept in {#extra} under dotted names
      # (+metadata.originSessionId+) and written back, so a folder written by
      # Claude Code keeps its metadata.
      #
      # Serde shape (empty and nil fields are left out):
      #
      #   {"id": "feedback_tabs", "name": "Tabs", "description": "...", "kind": "feedback",
      #    "source": "llm", "body": "...", "updated_at": "2026-11-27T14:30:45.123Z",
      #    "extra": {"metadata.node_type": "memory"}}
      #
      # @example
      #   e = Cosmos::Llm::Memory::MemoryEntry.create(:feedback, 'Tabs, not spaces', 'Indent with tabs.')
      #   e.id # => "feedback_tabs_not_spaces"
      MemoryEntry = Data.define(:id, :name, :description, :kind, :source, :body, :updated_at, :extra) do
        def initialize(id:, name:, kind:, description: '', source: nil, body: '', updated_at: nil, extra: {})
          super(id: id.to_s.freeze, name: name.to_s.freeze, description: description.to_s.freeze,
                kind: Memory.fetch_kind(kind), source: Memory.fetch_source(source), body: body.to_s.freeze,
                updated_at: updated_at&.to_s&.freeze,
                extra: (extra || {}).to_h { |k, v| [k.to_s.freeze, v.to_s.freeze] }.sort.to_h.freeze)
        end

        # An entry with an id minted from +kind+ and +name+ ({Memory.mint_id}).
        #
        # @param kind [Symbol, String]
        # @param name [String]
        # @param body [String]
        # @return [MemoryEntry]
        def self.create(kind, name, body = '', **fields)
          new(id: Memory.mint_id(kind, name), name: name, kind: kind, body: body, **fields)
        end

        # @return [MemoryEntry] a copy with this id
        def with_id(id) = with(id: id.to_s)

        # @return [MemoryEntry] a copy with this description
        def with_description(text) = with(description: text.to_s)

        # @return [MemoryEntry] a copy with this source
        def with_source(source) = with(source: Memory.fetch_source(source))

        # A copy with +updated_at+ set to +time+, in RFC 3339 with
        # milliseconds, in UTC.
        #
        # @param time [Time]
        # @return [MemoryEntry]
        def touched(time = Time.now)
          with(updated_at: time.getutc.strftime('%Y-%m-%dT%H:%M:%S.%LZ'))
        end

        # @return [String] the file name this entry is stored under
        def file_name = "#{id}.md"

        # Parses +<id>.md+ text.
        #
        # The kind comes from +type+, or from +metadata.type+ (Claude Code's
        # layout), and defaults to +:user+ when neither is set. +updated_at+
        # falls back to +metadata.modified+, and +name+ to the id.
        #
        # @param id [String]
        # @param text [String]
        # @return [MemoryEntry]
        # @raise [InvalidEntryError] for an unknown +type+ or +source+
        def self.from_markdown(id, text)
          fields, body = FrontMatter.parse(text)
          ty = fields.key?('type') ? fields.delete('type') : fields.delete('metadata.type')
          kind = ty.nil? || ty.empty? ? :user : Memory.kind(ty)
          raise InvalidEntryError, "unknown type '#{ty}'" unless kind

          src = fields.delete('source')
          source = src.nil? || src.empty? ? nil : Memory.source(src)
          raise InvalidEntryError, "unknown source '#{src}'" if source.nil? && !(src.nil? || src.empty?)

          at = fields.key?('updated_at') ? fields.delete('updated_at') : fields.delete('metadata.modified')
          name = fields.delete('name')
          name = id if name.nil? || Text.trim(name).empty?
          description = fields.delete('description') || ''
          new(id: id, name: name, description: description, kind: kind, source: source, body: body,
              updated_at: at.nil? || at.empty? ? nil : at, extra: fields)
        end

        # Renders the entry as +<id>.md+ text.
        #
        # When {#extra} holds +metadata.*+ keys (a Claude Code entry), +type+
        # and +updated_at+ are written as +metadata.type+ and
        # +metadata.modified+, where Claude Code looks for them.
        #
        # @return [String]
        def to_markdown
          nested = extra.keys.any? { |k| k.start_with?('metadata.') }
          fields = [['name', name], ['description', description.tr("\n", ' ')]]
          more = extra.dup
          if nested
            more['metadata.type'] = kind.to_s
            more['metadata.modified'] = updated_at if updated_at
          else
            fields << ['type', kind.to_s]
          end
          fields << ['source', source.to_s] if source
          fields << ['updated_at', updated_at] if !nested && updated_at
          FrontMatter.render(fields + more.sort.to_a, body)
        end

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'id' => id, 'name' => name }
          hash['description'] = description unless description.empty?
          hash['kind'] = kind.to_s
          hash['source'] = source.to_s if source
          hash['body'] = body unless body.empty?
          hash['updated_at'] = updated_at if updated_at
          hash['extra'] = extra.dup unless extra.empty?
          hash
        end

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)

        # @param hash [Hash] string or symbol keys
        # @return [MemoryEntry]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(id: h.fetch('id'), name: h.fetch('name'), description: h['description'] || '',
              kind: h.fetch('kind'), source: h['source'], body: h['body'] || '', updated_at: h['updated_at'],
              extra: h['extra'] || {})
        end
      end
    end
  end
end
