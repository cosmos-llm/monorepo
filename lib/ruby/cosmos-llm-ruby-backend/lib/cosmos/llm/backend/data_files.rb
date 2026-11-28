# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # The data files this gem shares with the Rust crate
      # +cosmos-llm-backend+.
      #
      # The crate's +data/+ directory holds the canonical copies. A packaged
      # gem carries copies of them in its own +data/+ directory, written by
      # +rake data:sync+ (a prerequisite of +rake build+) and git-ignored.
      # {path} prefers the canonical file, so a checkout of the repository
      # always reads the crate's copy, and falls back to the gem's copy
      # outside the repository.
      #
      # This file has no dependencies, so the gemspec and the Rakefile can
      # load it.
      module DataFiles
        # The gem's root directory.
        GEM_ROOT = File.expand_path('../../../..', __dir__)

        # The Rust crate that owns the canonical files (and the shared test
        # fixtures, which are not shipped).
        RUST_CRATE_DIR = File.expand_path('../../rust/cosmos-llm-backend', GEM_ROOT)

        # The canonical files' directory.
        CANONICAL_DIR = File.join(RUST_CRATE_DIR, 'data')

        # Where a packaged gem keeps its copies.
        BUNDLED_DIR = File.join(GEM_ROOT, 'data')

        # The shared files: the built-in backend specs and the tool-name map.
        NAMES = %w[backends.json tool_names.json].freeze

        # @param name [String] one of {NAMES}
        # @return [String] the canonical file in the Rust crate
        def self.canonical_path(name)
          File.join(CANONICAL_DIR, name)
        end

        # @param name [String] one of {NAMES}
        # @return [String] the gem's copy
        def self.bundled_path(name)
          File.join(BUNDLED_DIR, name)
        end

        # The file to read: the canonical one when it exists, else the gem's
        # copy.
        #
        # @param name [String] one of {NAMES}
        # @return [String]
        def self.path(name)
          canonical = canonical_path(name)
          File.file?(canonical) ? canonical : bundled_path(name)
        end

        # @return [Array<String>] the copies' paths relative to {GEM_ROOT},
        #   as listed in the gemspec's +files+
        def self.gem_files
          NAMES.map { |name| File.join('data', name) }
        end

        # Copies the canonical files into {BUNDLED_DIR}. A file whose
        # canonical copy is missing (outside the repository) keeps the gem's
        # copy.
        #
        # @return [Array<String>] the copies written
        # @raise [RuntimeError] when a file has neither copy
        def self.sync!
          require 'fileutils'
          FileUtils.mkdir_p(BUNDLED_DIR)
          NAMES.filter_map { |name| copy(name) }
        end

        # @api private
        # @return [String, nil] the copy written, nil when the gem's copy is kept
        def self.copy(name)
          source = canonical_path(name)
          target = bundled_path(name)
          if File.file?(source)
            FileUtils.cp(source, target)
            target
          elsif !File.file?(target)
            raise "#{name}: neither #{source} nor #{target} exists"
          end
        end
        private_class_method :copy
      end
    end
  end
end
