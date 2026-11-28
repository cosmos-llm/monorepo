# frozen_string_literal: true

require 'json'
require 'pathname'

module Cosmos
  module Llm
    module Tool
      # Statuses of a {DeliverableCheck}, as the Rust +DeliverableStatus+
      # names them:
      #
      #   +valid+              the file is there, was written as required,
      #                        and has the right type
      #   +not_succeeded+      the run itself did not finish, so its
      #                        output is not checked
      #   +no_artifact+        the run wrote no files, and the entry does
      #                        not exist
      #   +entry_missing+      the run wrote files, but not the entry,
      #                        which does not exist
      #   +entry_not_touched+  the entry exists, but the run never wrote it
      #   +entry_unreadable+   the entry cannot be read, or is a directory
      #   +type_mismatch+      the entry is not the declared media type
      #   +invalid_path+       the path is absolute, empty, or climbs out
      #                        with +..+
      DELIVERABLE_STATUSES = %i[valid not_succeeded no_artifact entry_missing entry_not_touched entry_unreadable
                                type_mismatch invalid_path].freeze

      # A file a run must produce: the Ruby half of the Rust
      # +cosmos_llm_tool::contract+ (+lib/TODO/-1120+). +path+ is relative
      # to the workspace root; +media_type+ is optional;
      # +must_be_written_this_run+ means a file left over from before the
      # run does not count.
      #
      # {#check} reads the declared file through a filesystem ({ContractFs})
      # and compares it with {RunWrites}, what the run wrote. Round-trips
      # the Rust +output_contract+ golden.
      #
      # @example
      #   contract = Cosmos::Llm::Tool::OutputContract.new(path: 'report.md', must_be_written_this_run: true)
      #   contract.check(true, { 'report.md' => '# Q3' }, Cosmos::Llm::Tool::RunWrites.new).status
      #   # => :entry_not_touched
      OutputContract = Data.define(:path, :media_type, :must_be_written_this_run) do
        def initialize(path:, media_type: nil, must_be_written_this_run: false)
          super(path: path.to_s, media_type: media_type&.to_s,
                must_be_written_this_run: must_be_written_this_run ? true : false)
        end

        # @param value [OutputContract, Hash, String] a path is a contract
        #   with no type and no this-run requirement
        # @return [OutputContract]
        def self.coerce(value)
          case value
          when OutputContract then value
          when Hash then from_h(value)
          else new(path: value)
          end
        end

        # @param hash [Hash] the serde shape, string or symbol keys
        # @return [OutputContract]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_sym)
          new(**h.slice(*members))
        end

        # @return [OutputContract] requiring +media_type+
        def with_media_type(media_type) = with(media_type: media_type.to_s)

        # @return [OutputContract] requiring a write during the run
        def written_this_run = with(must_be_written_this_run: true)

        # Checks the contract. Reads the file from +filesystem+, nothing else.
        #
        # @param succeeded [Boolean] whether the run itself finished
        # @param filesystem [Object] anything {ContractFs.coerce} takes
        # @param writes [RunWrites] what the run wrote
        # @return [DeliverableCheck]
        def check(succeeded, filesystem, writes)
          return invalid_path if ContractFs.escapes?(path)
          return result(:not_succeeded) unless succeeded

          filesystem = ContractFs.coerce(filesystem)
          target = filesystem.normalize(path)
          kind = filesystem.kind(target)
          return missing(writes) if kind.nil?
          return not_touched if must_be_written_this_run && !writes.include?(target, filesystem)

          readable(filesystem, target, kind)
        end

        # @return [Hash] the Rust serde shape
        def to_h
          h = { 'path' => path }
          h['media_type'] = media_type if media_type
          h['must_be_written_this_run'] = must_be_written_this_run
          h
        end

        def to_json(*args) = to_h.to_json(*args)

        private

        def result(status, detail = nil) = DeliverableCheck.new(status: status, path: path, detail: detail)

        def invalid_path = result(:invalid_path, 'the path must be relative and stay inside the workspace')

        def not_touched = result(:entry_not_touched, 'the file exists, but this run did not write it')

        def missing(writes)
          return result(:no_artifact, 'the run wrote no files') if writes.paths.empty?

          result(:entry_missing, "the run wrote #{writes.paths.size} other file(s), not this one")
        end

        def readable(filesystem, target, kind)
          return result(:entry_unreadable, 'the path is a directory') if kind == :dir

          bytes = filesystem.read(target)
          why = media_type && MediaTypes.mismatch(path, media_type, bytes)
          why ? result(:type_mismatch, why) : result(:valid)
        rescue StandardError => e
          result(:entry_unreadable, e.message)
        end
      end

      # What {OutputContract#check} found. Mirrors the Rust
      # +DeliverableCheck+ (+detail+ left out when nil).
      DeliverableCheck = Data.define(:status, :path, :detail) do
        def initialize(status:, path:, detail: nil)
          status = status.to_sym
          unless DELIVERABLE_STATUSES.include?(status)
            raise ArgumentError,
                  "unknown deliverable status #{status.inspect}"
          end

          super(status: status, path: path.to_s, detail: detail&.to_s)
        end

        # @param hash [Hash, DeliverableCheck]
        # @return [DeliverableCheck]
        def self.from_h(hash)
          return hash if hash.is_a?(DeliverableCheck)

          h = hash.transform_keys(&:to_sym)
          new(**h.slice(*members))
        end

        # @return [Boolean] whether the contract was met
        def valid? = status == :valid

        # @return [Boolean] whether the run's output failed the contract:
        #   anything but +valid+ and +not_succeeded+ (the run's failure,
        #   not the contract's)
        def failed? = !%i[valid not_succeeded].include?(status)

        # @return [Hash] the Rust serde shape
        def to_h
          h = { 'status' => status.to_s, 'path' => path }
          h['detail'] = detail if detail
          h
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # The files a run wrote, as the tools named them, in the order first
      # written. Built by hand, from a run's events ({.from_events}), or by
      # a preset +Workspace+ (+run_writes+). Paths are compared after
      # {ContractFs} normalization, so +/out/a.md+ and +out/a.md+ match.
      # Mirrors the Rust +RunWrites+.
      RunWrites = Data.define(:paths) do
        def initialize(paths: [])
          super(paths: Array(paths).map(&:to_s).uniq.freeze)
        end

        # The paths that successful writes named in +events+: a call whose
        # traits say it writes and whose input has a +file_path+ or
        # +path+, and that finished without error.
        #
        # @param events [Array<Hash>] AgentEvents in their serde shape
        # @yield [name, input] the call's {CallTraits}
        # @return [RunWrites]
        def self.from_events(events)
          pending = {}
          paths = []
          Array(events).each do |event|
            f = ->(k) { RunFailures.field(event, k) }
            case f.call(:type).to_s
            when 'tool_call_ready'
              path = RunWrites.target_path(f.call(:input))
              pending[f.call(:call_id).to_s] = path if path && yield(f.call(:name).to_s, f.call(:input) || {}).writes?
            when 'tool_finished'
              path = pending.delete(f.call(:call_id).to_s)
              paths << path if path && !RunFailures.field(f.call(:result) || {}, :is_error)
            end
          end
          new(paths: paths)
        end

        # The path a file tool's arguments name: +file_path+, then +path+.
        #
        # @param input [Hash, nil]
        # @return [String, nil]
        def self.target_path(input)
          return nil unless input.is_a?(Hash)

          value = %w[file_path path].lazy.map { |k| input[k] || input[k.to_sym] }.find { |v| !v.nil? }
          value.is_a?(String) ? value : nil
        end

        # @return [RunWrites] with +path+ added, once
        def add(path) = RunWrites.new(paths: [*paths, path.to_s])

        # @param path [String] a normalized path
        # @param filesystem [ContractFs::Base] normalizes the written paths
        # @return [Boolean] whether the run wrote +path+
        def include?(path, filesystem) = paths.any? { |p| filesystem.normalize(p) == path }

        # @return [Hash] the Rust serde shape
        def to_h = { 'paths' => paths.dup }

        def to_json(*args) = to_h.to_json(*args)
      end

      # The filesystem an {OutputContract} is checked against. {.coerce}
      # takes:
      #
      # - a +Hash+ of path => content (a test, or a snapshot);
      # - a +String+ or +Pathname+, a directory on disk;
      # - anything with +find(path)+ returning a file with +content+, or
      #   nil: a preset +Workspace+, a +VirtualFilesystem::Store+. With
      #   +entries+ (+[{ path:, ... }]+) a directory is told from a
      #   missing file.
      module ContractFs
        # Whether +path+ is empty, absolute or climbs out with +..+.
        #
        # @param path [String]
        # @return [Boolean]
        def self.escapes?(path)
          path = path.to_s
          path.strip.empty? || path.start_with?('/') || Pathname.new(path).absolute? ||
            path.split(%r{[/\\]}).include?('..')
        end

        # @param filesystem [Object]
        # @return [Base]
        def self.coerce(filesystem)
          case filesystem
          when Base then filesystem
          when Hash then HashFs.new(filesystem)
          when String, Pathname then DirFs.new(filesystem)
          else
            return StoreFs.new(filesystem) if filesystem.respond_to?(:find)

            raise ArgumentError, "cannot check a contract against #{filesystem.class}"
          end
        end

        # What every filesystem answers.
        class Base
          # @param path [String]
          # @return [String] relative, with +.+ segments and slashes tidied
          def normalize(path)
            path.to_s.split(%r{[/\\]+}).reject { |s| s.empty? || s == '.' }.join('/')
          end

          # @return [Symbol, nil] +:file+, +:dir+ or nil
          def kind(path) = raise NotImplementedError

          # @return [String] the file's bytes
          def read(path) = raise NotImplementedError
        end

        # A Hash of path => content.
        class HashFs < Base
          def initialize(files)
            super()
            @files = files.to_h { |p, c| [normalize(p), c.to_s] }
          end

          def kind(path)
            return :file if @files.key?(path)

            @files.keys.any? { |p| p.start_with?("#{path}/") } ? :dir : nil
          end

          def read(path) = @files.fetch(path)
        end

        # A directory on disk.
        class DirFs < Base
          def initialize(root)
            super()
            @root = File.expand_path(root.to_s)
          end

          def normalize(path)
            path = path.to_s
            path = path.delete_prefix(@root) if path.start_with?("#{@root}/")
            super
          end

          def kind(path)
            full = File.join(@root, path)
            return :dir if File.directory?(full)

            File.exist?(full) ? :file : nil
          end

          def read(path) = File.binread(File.join(@root, path))
        end

        # A store or workspace with +find+.
        class StoreFs < Base
          def initialize(store)
            super()
            @store = store
          end

          def kind(path)
            return :file if @store.find(path)
            return nil unless @store.respond_to?(:entries)

            @store.entries.any? { |e| normalize(e[:path] || e['path']).start_with?("#{path}/") } ? :dir : nil
          end

          def read(path)
            file = @store.find(path) or raise IOError, "#{path} is gone"
            file.content.to_s
          end
        end
      end

      # Media types guessed from a file extension, and the check
      # {OutputContract} makes.
      # @api private
      module MediaTypes
        BY_EXTENSION = {
          'md' => 'text/markdown', 'markdown' => 'text/markdown', 'txt' => 'text/plain', 'html' => 'text/html',
          'htm' => 'text/html', 'css' => 'text/css', 'csv' => 'text/csv', 'json' => 'application/json',
          'yaml' => 'application/yaml', 'yml' => 'application/yaml', 'toml' => 'application/toml',
          'xml' => 'application/xml', 'svg' => 'image/svg+xml', 'png' => 'image/png', 'jpg' => 'image/jpeg',
          'jpeg' => 'image/jpeg', 'gif' => 'image/gif', 'pdf' => 'application/pdf', 'js' => 'text/javascript'
        }.freeze

        TEXTUAL = %w[application/json application/yaml application/toml application/xml].freeze

        # Why +bytes+ at +path+ cannot be +expected+, or nil: the extension
        # must not say otherwise, text must be UTF-8, and JSON must parse.
        def self.mismatch(path, expected, bytes)
          expected = expected.split(';').first.to_s.strip.downcase
          guessed = BY_EXTENSION[File.extname(path).delete_prefix('.').downcase]
          return "the extension says #{guessed}, not #{expected}" if guessed && guessed != expected
          return 'the file is not UTF-8 text' if textual?(expected) && !utf8?(bytes)

          'the file is not valid JSON' if json?(expected) && !json_parses?(bytes)
        end

        def self.textual?(type)
          type.start_with?('text/') || type.end_with?('+json', '+xml') || TEXTUAL.include?(type)
        end

        def self.json?(type) = type == 'application/json' || type.end_with?('+json')

        def self.utf8?(bytes) = bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?

        def self.json_parses?(bytes)
          JSON.parse(bytes)
          true
        rescue JSON::ParserError
          false
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
