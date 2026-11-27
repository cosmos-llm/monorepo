# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    class ModelRegistry
      # Where the registry's data comes from, and how a file becomes a
      # registry. Extended into {ModelRegistry}.
      module Loading
        # The snapshot format version this reader understands.
        SNAPSHOT_VERSION = 1

        # The Rust crate that owns the canonical snapshot.
        RUST_CRATE_DIR = File.expand_path('../../../../../../rust/cosmos-llm-rust', __dir__)

        # The canonical snapshot, shared with the Rust client.
        SNAPSHOT_PATH = File.join(RUST_CRATE_DIR, 'data', 'models.json')

        # A copy shipped inside a packaged gem, read when {SNAPSHOT_PATH} is
        # not there (outside this repository).
        BUNDLED_PATH = File.expand_path('../../../../data/models.json', __dir__)

        # The snapshot to load: +CLLM_MODELS_SNAPSHOT+, else {SNAPSHOT_PATH},
        # else {BUNDLED_PATH}.
        #
        # @return [String, nil] nil when none exists
        def snapshot_path
          [ENV.fetch('CLLM_MODELS_SNAPSHOT', nil), SNAPSHOT_PATH, BUNDLED_PATH].compact.find { |p| File.file?(p) }
        end

        # User files laid over the snapshot: +CLLM_MODELS_FILE+, else
        # +$XDG_CONFIG_HOME/cosmos-llm/models.json+ (by default
        # +~/.config/cosmos-llm/models.json+). Missing files are skipped.
        #
        # @return [Array<String>]
        def override_paths
          return [ENV.fetch('CLLM_MODELS_FILE')] if ENV.key?('CLLM_MODELS_FILE')

          config = ENV.fetch('XDG_CONFIG_HOME') { File.join(Dir.home, '.config') }
          [File.join(config, 'cosmos-llm', 'models.json')]
        rescue ArgumentError # no home directory
          []
        end

        # Reads a snapshot and the override files.
        #
        # @param snapshot [String, nil] path; nil gives an empty registry
        # @param overrides [Array<String>] paths; missing ones are skipped
        # @return [ModelRegistry]
        # @raise [ArgumentError] for a snapshot of a newer version
        def load(snapshot: snapshot_path, overrides: override_paths)
          registry = snapshot ? from_h(JSON.parse(File.read(snapshot))) : new
          overrides.each { |path| registry.load_overrides(path) if File.file?(path) }
          registry
        end

        # @param hash [Hash, Array] a snapshot (+v+, +aliases+, +models+), or
        #   a bare list of model hashes
        # @return [ModelRegistry]
        # @raise [ArgumentError] for a snapshot of a newer version
        def from_h(hash)
          return new(hash) if hash.is_a?(Array)

          hash = hash.transform_keys(&:to_s)
          version = hash.fetch('v', SNAPSHOT_VERSION)
          raise ArgumentError, "unsupported model snapshot version #{version}" if version > SNAPSHOT_VERSION

          new(hash['models'] || [], aliases: hash['aliases'] || {})
        end

        # Lowercases, drops a vendor prefix (+anthropic/+) and a variant
        # suffix (+:free+), and turns dots into dashes, as the Rust
        # +normalize+ does.
        #
        # @param id [String]
        # @return [String]
        def normalize(id)
          id.to_s.split('/').last.to_s.split(':').first.to_s.downcase.tr('.', '-')
        end
      end
    end
  end
end
