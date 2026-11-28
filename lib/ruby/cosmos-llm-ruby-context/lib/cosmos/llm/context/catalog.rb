# frozen_string_literal: true

require_relative 'errors'
require_relative 'plan'

module Cosmos
  module Llm
    # Catalog types for the prompt plan; see {Catalog}.
    module Context
      # Where a {CatalogEntry}'s full text lives: inline, a virtual
      # filesystem path, or a store key. Tagged as Rust's +BodyRef+.
      module BodyRef
        # The text itself.
        Inline = Data.define(:text) do
          def initialize(text:) = super(text: text.to_s)

          # @return [Hash]
          def to_h = { 'type' => 'inline', 'text' => text }
        end

        # A file in a virtual filesystem, relative to its root.
        Vfs = Data.define(:path) do
          def initialize(path:) = super(path: path.to_s)

          # @return [Hash]
          def to_h = { 'type' => 'vfs', 'path' => path }
        end

        # A key in a key-value store.
        Store = Data.define(:key) do
          def initialize(key:) = super(key: key.to_s)

          # @return [Hash]
          def to_h = { 'type' => 'store', 'key' => key }
        end

        # @return [Inline]
        def self.inline(text) = Inline.new(text: text)

        # @return [Vfs]
        def self.vfs(path) = Vfs.new(path: path)

        # @return [Store]
        def self.store(key) = Store.new(key: key)

        # @return [Inline, Vfs, Store]
        def self.from_h(hash)
          case (type = Plan.required(hash, :type))
          when 'inline' then inline(Plan.required(hash, :text))
          when 'vfs' then vfs(Plan.required(hash, :path))
          when 'store' then store(Plan.required(hash, :key))
          else raise ArgumentError, "unknown body ref type #{type.inspect}"
          end
        end

        # @return [Inline, Vfs, Store]
        def self.coerce(value)
          case value
          when Inline, Vfs, Store then value
          when Hash then from_h(value)
          else raise ArgumentError, "not a body ref: #{value.inspect}"
          end
        end
      end

      # Resolvers for the {BodyRef}s of a catalog (Rust's +BodySource+). A
      # source answers +read_body(ref)+ with the text, or nil when it has
      # none. Inline bodies never reach it.
      #
      # {BodySources.coerce} wraps what callers usually have: nil (inline
      # only), a Hash (store keys), a virtual {Filesystem} or anything with
      # +find_file+ (vfs paths), a VFS +Store+ (anything with +read+ and
      # +list+; vfs paths), a Proc, or an Array of these tried in order.
      module BodySources
        # Resolves nothing: for catalogs whose bodies are all inline.
        class InlineOnly
          # @return [nil]
          def read_body(_ref) = nil
        end

        # Store refs from a Hash.
        class HashBodies
          def initialize(hash)
            @hash = hash
          end

          # @return [String, nil]
          def read_body(ref)
            return nil unless ref.is_a?(BodyRef::Store)

            value = @hash.key?(ref.key) ? @hash[ref.key] : @hash[ref.key.to_sym]
            value&.to_s
          end
        end

        # Vfs refs from a virtual filesystem tree.
        class FilesystemBodies
          def initialize(filesystem)
            @filesystem = filesystem
          end

          # @return [String, nil]
          def read_body(ref)
            return nil unless ref.is_a?(BodyRef::Vfs)

            @filesystem.find_file(ref.path)&.content
          end
        end

        # Vfs refs from a VFS store (+read(path)+ raising when missing).
        class StoreBodies
          def initialize(store)
            @store = store
          end

          # @return [String, nil]
          def read_body(ref)
            return nil unless ref.is_a?(BodyRef::Vfs)

            @store.read(ref.path)
          rescue StandardError
            nil
          end
        end

        # Tries each source in order.
        class Chain
          def initialize(sources)
            @sources = sources
          end

          # @return [String, nil]
          def read_body(ref)
            @sources.each do |s|
              text = s.read_body(ref)
              return text unless text.nil?
            end
            nil
          end
        end

        # A Proc called with the ref.
        class Callable
          def initialize(callable)
            @callable = callable
          end

          # @return [String, nil]
          def read_body(ref) = @callable.call(ref)&.to_s
        end

        # @return [#read_body]
        def self.coerce(source)
          if source.nil? then InlineOnly.new
          elsif source.respond_to?(:read_body) then source
          elsif source.is_a?(Hash) then HashBodies.new(source)
          elsif source.is_a?(Array) then Chain.new(source.map { |s| coerce(s) })
          elsif source.respond_to?(:find_file) then FilesystemBodies.new(source)
          elsif source.respond_to?(:read) && source.respond_to?(:list) then StoreBodies.new(source)
          elsif source.respond_to?(:call) then Callable.new(source)
          else raise ArgumentError, "not a body source: #{source.inspect}"
          end
        end
      end

      # An id or body {Catalog#fetch} cannot return. +reason+ is
      # +:unknown_entry+ (the message lists the valid ids, so the model can
      # correct itself) or +:missing_body+. Messages are Rust's
      # +CatalogError+ ones.
      class CatalogError < Error
        # @return [Symbol]
        attr_reader :reason

        # @return [Array<String>] every id the catalog has (for +:unknown_entry+)
        attr_reader :valid

        def initialize(reason, message, valid: [])
          @reason = reason
          @valid = valid
          super(message)
        end
      end

      # One fetchable entry: the id the model fetches it by, a one-line
      # label shown in the index, and where the full text lives.
      CatalogEntry = Data.define(:id, :label, :body) do
        def initialize(id:, label:, body:)
          super(id: id.to_s, label: label.to_s, body: BodyRef.coerce(body))
        end

        # @return [Hash]
        def to_h = { 'id' => id, 'label' => label, 'body' => body.to_h }

        # @return [CatalogEntry]
        def self.from_h(hash)
          new(id: Plan.required(hash, :id), label: Plan.required(hash, :label), body: Plan.required(hash, :body))
        end
      end

      # What {Catalog#lower} produced: zero or one sections, and the ids left
      # out of the inline form to fit the byte cap (always empty for the
      # index form).
      CatalogLowering = Data.define(:sections, :omitted)

      # Catalogs (1103): an index of reference material in the prompt, and
      # the full text of each entry fetched on demand. Mirrors Rust's
      # +catalog.rs+; {#to_h}/{.from_h} use its serde shape.
      #
      # {#lower} gives, for a run with tools, an index of +- id: label+ lines
      # and an instruction to read the entry with the +catalog_fetch+ tool
      # (+Cosmos::Llm::Tool::Preset.catalog_fetch+); for a run without
      # tools, every body inline, because an index the model cannot
      # dereference is no use. Over the byte cap, the first entries that fit
      # are kept and the rest are named as left out.
      #
      # {#fetch} looks the id up in the catalog's own entries before reading
      # anything, so a path from the model never reaches a filesystem: only
      # the +body+ refs written into the catalog are ever read.
      #
      # @example
      #   catalog = Catalog.new(name: 'palettes')
      #                    .with_entry(CatalogEntry.new(id: 'dusk', label: 'Muted purples',
      #                                                 body: BodyRef.inline('#2b2d42 ...')))
      #   catalog.lower(RunProfile.with_tools).sections[0].rendered # includes "- dusk: Muted purples"
      #   catalog.lower(RunProfile.text_only).sections[0].rendered  # includes "#2b2d42"
      Catalog = Data.define(:name, :entries, :fetch_hint, :inline_cap_bytes) do
        def initialize(name:, entries: [], fetch_hint: nil, inline_cap_bytes: nil)
          super(name: name.to_s, entries: entries.map { |e| e.is_a?(CatalogEntry) ? e : CatalogEntry.from_h(e) }.freeze,
                fetch_hint: fetch_hint&.to_s, inline_cap_bytes: inline_cap_bytes&.to_i)
        end

        # @return [Catalog] with +entry+ appended
        def with_entry(entry) = with(entries: entries + [entry])

        # @return [Catalog] with the instruction under the index replaced
        def with_fetch_hint(hint) = with(fetch_hint: hint.to_s)

        # @return [Catalog] with the inline byte cap set
        def with_inline_cap(bytes) = with(inline_cap_bytes: bytes.to_i)

        # @return [Array<String>] every entry id, in order
        def ids = entries.map(&:id)

        # @return [Boolean]
        def empty? = entries.empty?

        # The entry +id+. Reads nothing.
        #
        # @raise [CatalogError] +:unknown_entry+, listing the valid ids
        # @return [CatalogEntry]
        def entry(id)
          entries.find { |e| e.id == id.to_s } or
            raise CatalogError.new(:unknown_entry,
                                   "catalog #{name.inspect} has no entry #{id.to_s.inspect}; " \
                                   "valid ids: #{ids.join(', ')}", valid: ids)
        end

        # The full text of entry +id+. The id is checked against the entries
        # first, so an unknown id reads nothing from +source+.
        #
        # @param source see {BodySources.coerce}
        # @raise [CatalogError] +:unknown_entry+ or +:missing_body+
        # @return [String]
        def fetch(id, source = nil) = body_of(entry(id), BodySources.coerce(source))

        # @return [String] the instruction under the index
        def hint
          fetch_hint || "Before using an entry, call `#{Catalogs::FETCH_TOOL}` with catalog \"#{name}\" " \
                        'and its id to read it in full. Do not work from the label alone.'
        end

        # The index: a header, one +- id: label+ line per entry, then {#hint}.
        #
        # @return [String]
        def index_text
          "Catalog \"#{name}\":\n#{entries.map { |e| "- #{e.id}: #{e.label}\n" }.join}#{hint}"
        end

        # Every entry in full, cut to the byte cap. The cap counts the header
        # and the kept entries; the line naming what was left out comes on
        # top.
        #
        # @param source see {BodySources.coerce}
        # @raise [CatalogError] +:missing_body+
        # @return [Array(String, Array<String>)] the text and the omitted ids
        def inline_text(source = nil)
          source = BodySources.coerce(source)
          cap = inline_cap_bytes || Catalogs::DEFAULT_INLINE_CAP_BYTES
          out = "Catalog \"#{name}\", every entry in full:"
          omitted = []
          entries.each do |e|
            next omitted << e.id unless omitted.empty?

            chunk = "\n\n## #{e.id}: #{e.label}\n\n#{body_of(e, source)}"
            if out.bytesize + chunk.bytesize > cap
              omitted << e.id
            else
              out << chunk
            end
          end
          unless omitted.empty?
            n = omitted.length
            out << "\n\n(#{n} more #{n == 1 ? 'entry' : 'entries'} left out to stay under #{cap} bytes: " \
                   "#{omitted.join(', ')}.)"
          end
          [out, omitted.freeze]
        end

        # The catalog as sections for a run with +profile+: the index when
        # the run has tools, else the bodies inline. The section is
        # +:catalog_index+, labelled with the catalog's name, and requires
        # tools or no tools to match the form chosen. The index form reads no
        # bodies.
        #
        # @param profile [RunProfile]
        # @param source see {BodySources.coerce}
        # @raise [CatalogError] +:missing_body+ when the inline form cannot read a body
        # @return [CatalogLowering]
        def lower(profile = RunProfile.with_tools, source = nil)
          return CatalogLowering.new(sections: [].freeze, omitted: [].freeze) if empty?

          if profile.tools
            text = index_text
            requires = ProfilePredicate.tools
            omitted = []
          else
            text, omitted = inline_text(source)
            requires = ProfilePredicate.no_tools
          end
          section = PromptSection.text(:catalog_index, text, label: name, requires: requires)
          CatalogLowering.new(sections: [section].freeze, omitted: omitted.freeze)
        end

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'name' => name, 'entries' => entries.map(&:to_h) }
          hash['fetch_hint'] = fetch_hint if fetch_hint
          hash['inline_cap_bytes'] = inline_cap_bytes if inline_cap_bytes
          hash
        end

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)

        # @return [Catalog]
        def self.from_h(hash)
          new(name: Plan.required(hash, :name), entries: Plan.fetch(hash, :entries) || [],
              fetch_hint: Plan.fetch(hash, :fetch_hint), inline_cap_bytes: Plan.fetch(hash, :inline_cap_bytes))
        end

        private

        def body_of(entry, source)
          text = entry.body.is_a?(BodyRef::Inline) ? entry.body.text : source.read_body(entry.body)
          return text unless text.nil?

          raise CatalogError.new(:missing_body, "catalog #{name.inspect}: the body of #{entry.id.inspect} " \
                                                'could not be read')
        end
      end

      # Catalog constants.
      module Catalogs
        # The name of the tool that fetches catalog entries.
        FETCH_TOOL = 'catalog_fetch'

        # The inline byte cap when a catalog sets none.
        DEFAULT_INLINE_CAP_BYTES = 32 * 1024
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
