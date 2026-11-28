# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # Why a spec, or a file of specs, was not added.
      class RegistryError < StandardError; end

      # Another spec already has this id. Use {Registry#replace} to override
      # it on purpose.
      class DuplicateBackend < RegistryError
        # @return [String]
        attr_reader :id

        def initialize(id)
          @id = id
          super("duplicate backend id #{id.inspect}")
        end
      end

      # {BackendSpec#validate} failed.
      class InvalidBackend < RegistryError
        # @return [String]
        attr_reader :id
        # @return [Array<String>]
        attr_reader :errors

        def initialize(id, errors)
          @id = id
          @errors = errors
          super("backend #{id.inspect} is invalid: #{errors.join('; ')}")
        end
      end

      # The file is not a backend set, or its envelope is newer than this gem
      # reads.
      class MalformedBackendSet < RegistryError; end

      # What loading a file did: the ids added, and the entries skipped with
      # the reason. One bad entry never stops the rest from loading.
      LoadReport = Data.define(:loaded, :skipped)

      # Backend specs by id, in insertion order. Mirrors the Rust +Registry+.
      #
      # @example
      #   reg = Cosmos::Llm::Backend::Registry.builtin
      #   reg.ids # => ["claude", "codex", "codex-app-server", "pi", "opencode", "gemini"]
      class Registry
        include Enumerable

        # The built-in specs: the canonical file in the Rust crate, else the
        # gem's copy ({DataFiles}).
        #
        # @return [Registry]
        # @raise [RegistryError] when the file does not load cleanly
        def self.builtin
          @builtin_set ||= BackendSet.from_h(JSON.parse(File.read(DataFiles.path('backends.json'))))
          reg = new
          @builtin_set.backends.each { |spec| reg.insert(spec) }
          reg
        end

        def initialize
          @specs = []
        end

        # Adds a spec.
        #
        # @param spec [BackendSpec, Hash]
        # @return [self]
        # @raise [DuplicateBackend] when the id is taken
        # @raise [InvalidBackend] when the spec does not validate
        def insert(spec)
          spec = coerce(spec)
          raise DuplicateBackend, spec.id if get(spec.id)

          check!(spec)
          @specs << spec
          self
        end

        # Adds a spec, replacing any with the same id in place.
        #
        # @param spec [BackendSpec, Hash]
        # @return [BackendSpec, nil] the spec replaced
        # @raise [InvalidBackend]
        def replace(spec)
          spec = coerce(spec)
          check!(spec)
          index = @specs.index { |s| s.id == spec.id }
          unless index
            @specs << spec
            return nil
          end

          old = @specs[index]
          @specs[index] = spec
          old
        end

        # @param id [String, Symbol]
        # @return [BackendSpec, nil]
        def get(id) = @specs.find { |s| s.id == id.to_s }

        alias [] get

        # @return [Array<BackendSpec>]
        def specs = @specs.dup

        # @return [Array<String>]
        def ids = @specs.map(&:id)

        def each(&) = @specs.each(&)

        # Adds the specs of a {BackendSet} given as JSON text. Entries that
        # fail to parse, validate or insert are skipped and reported.
        #
        # @param src [String]
        # @return [LoadReport]
        # @raise [MalformedBackendSet]
        def load_json(src)
          load_value(JSON.parse(src))
        rescue JSON::ParserError => e
          raise MalformedBackendSet, "not a backend set: #{e.message}"
        end

        # Adds the specs of a backend-set file. TrongoScript has no Ruby
        # binding yet, so a +.trongo+ file raises; convert it with the Rust
        # crate (+trongo convert+) first.
        #
        # @param path [String]
        # @return [LoadReport]
        # @raise [MalformedBackendSet]
        def load_file(path)
          if File.extname(path) == '.trongo'
            raise MalformedBackendSet, "#{path}: .trongo files need the Rust crate; convert it to JSON first"
          end

          load_json(File.read(path))
        end

        # Adds the specs of a backend set already parsed.
        #
        # @param value [Hash]
        # @return [LoadReport]
        # @raise [MalformedBackendSet]
        def load_value(value)
          entries = envelope(value)
          loaded = []
          skipped = []
          entries.each_with_index do |entry, i|
            label = entry.is_a?(Hash) && entry['id'].is_a?(String) ? entry['id'].inspect : "backends[#{i}]"
            begin
              spec = BackendSpec.from_h(entry)
              insert(spec)
              loaded << spec.id
            rescue ArgumentError, KeyError, TypeError, RegistryError => e
              skipped << "#{label}: #{e.message}"
            end
          end
          LoadReport.new(loaded: loaded, skipped: skipped)
        end

        private

        def envelope(value)
          raise MalformedBackendSet, 'not a backend set: not an object' unless value.is_a?(Hash)

          version = value['v']
          raise MalformedBackendSet, 'not a backend set: missing `v`' unless version.is_a?(Integer) && version >= 0
          if version > BACKEND_SET_V
            raise MalformedBackendSet,
                  "backend set version #{version} is not supported (this gem reads #{BACKEND_SET_V})"
          end

          entries = value['backends']
          raise MalformedBackendSet, 'not a backend set: missing `backends` array' unless entries.is_a?(Array)

          entries
        end

        def coerce(spec) = spec.is_a?(BackendSpec) ? spec : BackendSpec.from_h(spec)

        def check!(spec)
          errors = spec.validate
          raise InvalidBackend.new(spec.id, errors) unless errors.empty?
        end
      end
    end
  end
end
