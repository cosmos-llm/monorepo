# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Memory
      # The config file in a memory folder.
      CONFIG_FILE = '.config.json'

      # Whether memory is read into prompts and whether extractors may write
      # it (the Rust +MemoryConfig+).
      #
      # Reading is on and writing is off by default: automatic extraction
      # from chat turned out to mint junk facts, so it proposes until the
      # user opts in.
      #
      # Serde shape: +{"v": 1, "read": true, "write": false}+. Missing keys
      # take these defaults; unknown keys are ignored.
      MemoryConfig = Data.define(:v, :read, :write) do
        def initialize(v: 1, read: true, write: false) # rubocop:disable Naming/MethodParameterName
          raise ConfigError, "v must be an unsigned integer, got #{v.inspect}" unless v.is_a?(Integer) && v >= 0

          { read: read, write: write }.each do |key, value|
            raise ConfigError, "#{key} must be a boolean, got #{value.inspect}" unless [true, false].include?(value)
          end
          super
        end

        # @return [MemoryConfig] a copy with +read+ set
        def with_read(read) = with(read: read)

        # @return [MemoryConfig] a copy with +write+ set
        def with_write(write) = with(write: write)

        # @return [Hash] the Rust serde shape
        def to_h = { 'v' => v, 'read' => read, 'write' => write }

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)

        # @param hash [Hash]
        # @return [MemoryConfig]
        # @raise [ConfigError] when a field has the wrong type
        def self.from_h(hash)
          raise ConfigError, "expected an object, got #{hash.class}" unless hash.is_a?(Hash)

          h = hash.transform_keys(&:to_s)
          new(v: h.fetch('v', 1), read: h.fetch('read', true), write: h.fetch('write', false))
        end

        # @param text [String] +.config.json+ text
        # @return [MemoryConfig]
        # @raise [ConfigError]
        def self.from_json(text)
          from_h(JSON.parse(text))
        rescue JSON::ParserError => e
          raise ConfigError, e.message
        end
      end

      # Every entry in a store, the index, and what could not be read (the
      # Rust +MemorySnapshot+). Entries are sorted by id.
      MemorySnapshot = Data.define(:entries, :index, :warnings) do
        def initialize(entries: [], index: MemoryIndex.new, warnings: [])
          super(entries: entries.sort_by(&:id).freeze, index: index, warnings: warnings.map(&:to_s).freeze)
        end

        # @param id [String]
        # @return [MemoryEntry, nil]
        def get(id) = entries.find { |e| e.id == id }

        # The active entries, in index order. Index lines with no entry are
        # skipped.
        #
        # @return [Array<MemoryEntry>]
        def active = index.active.filter_map { |id| get(id) }

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'entries' => entries.map(&:to_h), 'index' => index.to_h }
          hash['warnings'] = warnings.dup unless warnings.empty?
          hash
        end

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)

        # @param hash [Hash]
        # @return [MemorySnapshot]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(entries: h.fetch('entries', []).map { |e| MemoryEntry.from_h(e) },
              index: MemoryIndex.from_h(h.fetch('index', {})), warnings: h.fetch('warnings', []))
        end
      end

      # Where memory lives (the Rust +MemoryStore+ trait). An including class
      # provides +config+, +snapshot+, +put(entry, active:)+,
      # +set_active(id, active)+ and +remove(id)+; this module supplies
      # {#get}, {#render} and {#merge_profile} from those.
      #
      # Writes keep the index honest: +put+ writes the entry before it links
      # it, and +remove+ unlinks it before it deletes the file, so the index
      # never links a file that is not there yet.
      module MemoryStore
        # @param id [String]
        # @return [MemoryEntry, nil]
        def get(id) = snapshot.get(id)

        # Active memory as a +memory+ prompt section, or nil when +read+ is
        # off or nothing is active.
        #
        # @param options [RenderOptions]
        # @return [Cosmos::Llm::Context::PromptSection, nil]
        def render(options = RenderOptions.new)
          return nil unless config.read

          Memory.render_section(snapshot, options)
        end

        # Merges +fields+ into the profile entry ({PROFILE_ID}) by label and
        # writes it, creating and activating it if it does not exist. An
        # existing profile keeps its index state.
        #
        # @param fields [Hash, Array<Array(String, String)>]
        # @return [MemoryEntry] the merged profile
        def merge_profile(fields)
          snap = snapshot
          existing = snap.get(PROFILE_ID)
          base, active = existing ? [existing, snap.index.active?(PROFILE_ID)] : [Memory.empty_profile, true]
          merged = Memory.merge_profile(base, fields)
          put(merged, active: active)
          merged
        end
      end
    end
  end
end
