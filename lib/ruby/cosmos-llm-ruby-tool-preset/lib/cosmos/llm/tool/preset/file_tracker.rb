# frozen_string_literal: true

require 'monitor'
require 'cosmos/llm/virtual_filesystem'

module Cosmos
  module Llm
    module Tool
      module Preset
        # Remembers the digest of each file as the model last saw it, so
        # +write+ and +edit+ can refuse a file the model has not read, or one
        # that changed since it read it. The Ruby side of the Rust
        # +FileTracker+ read stamps (+cosmos-llm-coding-tools+, 130).
        #
        # A write by the tools records the new digest, so a write followed by
        # an edit does not trip the guard. Paths are normalized with
        # {VirtualFilesystem::Store.normalize_path}. Thread-safe.
        #
        # {#to_h} is plain data (+{ "v" => 1, "stamps" => { path => digest } }+)
        # so the tracker can be saved with a session and loaded with {.from_h}.
        #
        # @example
        #   tracker = FileTracker.new
        #   tracker.check('a.rb', 'sha256:1') # => :unread
        #   tracker.record('a.rb', 'sha256:1')
        #   tracker.check('a.rb', 'sha256:1') # => nil
        #   tracker.check('a.rb', 'sha256:2') # => :stale
        class FileTracker
          VERSION = 1

          # @param stamps [Hash{String => String}] path => digest
          def initialize(stamps = {})
            @stamps = stamps.to_h { |path, digest| [normalize(path), digest.to_s] }
            @lock = Monitor.new
          end

          # Records that the model has seen +digest+ for +path+, by reading
          # or writing it.
          #
          # @param path [String]
          # @param digest [String]
          # @return [String] the digest
          def record(path, digest)
            @lock.synchronize { @stamps[normalize(path)] = digest }
          end

          # The digest recorded for +path+, or nil.
          #
          # @param path [String]
          # @return [String, nil]
          def stamp(path)
            @lock.synchronize { @stamps[normalize(path)] }
          end

          # Why +path+ may not be overwritten now, or nil when it may.
          #
          # @param path [String]
          # @param current_digest [String] the file's digest now
          # @return [Symbol, nil] +:unread+, +:stale+ or nil
          def check(path, current_digest)
            recorded = stamp(path)
            return :unread if recorded.nil?

            :stale unless recorded == current_digest
          end

          # Drops the stamp for +path+ (for example after the file is deleted).
          #
          # @param path [String]
          # @return [void]
          def forget(path)
            @lock.synchronize { @stamps.delete(normalize(path)) }
          end

          # @return [Hash] +{ "v" => 1, "stamps" => { path => digest } }+
          def to_h
            @lock.synchronize { { 'v' => VERSION, 'stamps' => @stamps.sort.to_h } }
          end

          # @param hash [Hash] the {#to_h} shape (string or symbol keys)
          # @return [FileTracker]
          def self.from_h(hash)
            new(hash['stamps'] || hash[:stamps] || {})
          end

          private

          def normalize(path)
            VirtualFilesystem::Store.normalize_path(path.to_s)
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
