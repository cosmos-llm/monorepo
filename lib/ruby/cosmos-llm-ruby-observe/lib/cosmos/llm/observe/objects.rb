# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'

module Cosmos
  module Llm
    # Content-addressed object bodies for eval records. See {Cosmos::Llm::Observe}.
    module Observe
      # How sensitive a body or record is, least to most: the Rust
      # +Sensitivity+. Levels are ordered, so {.max} combines them. Records
      # at +:private+ or above are never put in a dataset automatically.
      module Sensitivity
        # Every level, least sensitive first. +internal+ is the default.
        LEVELS = %i[public internal private secret].freeze

        # The default level.
        DEFAULT = :internal

        # @param value [Symbol, String]
        # @return [Symbol]
        # @raise [ArgumentError] for an unknown level
        def self.coerce(value)
          raise ArgumentError, 'a sensitivity is required' if value.nil?

          Observe.enum(value, LEVELS, 'sensitivity')
        end

        # @return [Symbol] the more sensitive of the levels
        def self.max(*levels) = levels.map { |l| coerce(l) }.max_by { |l| LEVELS.index(l) }

        # @return [Boolean] whether a dataset needs an explicit promotion to
        #   include this level (+private+ or above)
        def self.needs_promotion?(level) = LEVELS.index(coerce(level)) >= LEVELS.index(:private)
      end

      # The media types lexical redaction can read, besides +text/*+ and the
      # +json+ / +xml+ structured suffixes.
      TEXT_MEDIA = %w[application/json application/xml application/yaml application/x-yaml application/toml
                      application/x-ndjson application/jsonl].freeze

      # Whether +media_type+ names text that lexical redaction can read: a
      # +text/*+ type, JSON, XML, YAML, TOML, NDJSON, or a +json+ / +xml+
      # suffix. Parameters (+; charset=...+) are ignored.
      #
      # @param media_type [String]
      # @return [Boolean]
      def self.text_media?(media_type)
        m = media_type.to_s.split(';').first.to_s.strip.downcase
        m.start_with?('text/') || m.end_with?('+json', '+xml') || TEXT_MEDIA.include?(m)
      end

      # A reference to a stored body; the Rust +ObjectRef+. An eval record
      # carries this, never the bytes.
      #
      # @!attribute [r] sha256
      #   @return [String] sha256 of the stored (redacted) body, lowercase hex; also its key
      # @!attribute [r] size
      #   @return [Integer] the stored body's length in bytes
      # @!attribute [r] media_type
      #   @return [String] e.g. +text/markdown+
      # @!attribute [r] storage
      #   @return [String] the name of the store holding the body
      # @!attribute [r] sensitivity
      #   @return [Symbol] one of {Sensitivity::LEVELS}
      # @!attribute [r] redacted
      #   @return [Boolean] whether the body was lexically redacted before it was stored
      ObjectRef = Data.define(:sha256, :size, :media_type, :storage, :sensitivity, :redacted) do
        def initialize(sha256:, size:, media_type:, storage:, sensitivity:, redacted:)
          super(sha256: sha256.to_s, size: Integer(size), media_type: media_type.to_s, storage: storage.to_s,
                sensitivity: Sensitivity.coerce(sensitivity), redacted: redacted ? true : false)
        end

        # @param hash [Hash]
        # @return [ObjectRef]
        def self.from_h(hash) = new(**members.to_h { |m| [m, Observe.fetch(hash, m)] })

        # @return [Hash] the serde shape
        def to_h
          { 'sha256' => sha256, 'size' => size, 'media_type' => media_type, 'storage' => storage,
            'sensitivity' => sensitivity.to_s, 'redacted' => redacted }
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # Why an object could not be stored or read; the Rust +ObjectError+.
      class ObjectError < StandardError; end

      # A stored body does not hash to its reference.
      class DamagedObjectError < ObjectError; end

      # A content-addressed store of object bodies; the Rust +ObjectStore+.
      #
      # **Bodies are frozen when they are stored.** {#freeze_file} reads the
      # file once and stores those bytes, so a later turn that overwrites the
      # file cannot change what a record refers to.
      #
      # **Bodies are redacted before they are hashed.** A text body (see
      # {Observe.text_media?}) that is valid UTF-8 is masked with
      # {Redactor#mask}, and the masked text is what is stored and hashed;
      # {ObjectRef#redacted} is true. Binary bodies cannot be redacted
      # lexically. They are stored as given, with +redacted: false+, and
      # their sensitivity is raised to at least +:private+, so a dataset never
      # includes one without an explicit promotion.
      #
      # The backend is anything with +get(key)+ (a hash or nil) and
      # +put(key, entry)+: {MemoryBackend} or {DiskBackend}. An entry is
      # +{"media_type" => ..., "text" => ...}+ or +{"media_type" => ..., "hex" => ...}+,
      # as in Rust.
      #
      # @example
      #   store = Cosmos::Llm::Observe::ObjectStore.memory
      #   ref = store.put('mail bob@example.com', 'text/plain')
      #   ref.redacted           # => true
      #   store.get_text(ref)    # => "mail [REDACTED:email]"
      class ObjectStore
        # Bodies in a hash, guarded by a mutex.
        class MemoryBackend
          def initialize
            @entries = {}
            @lock = Mutex.new
          end

          # @return [Hash, nil]
          def get(key) = @lock.synchronize { @entries[key] }

          # @return [void]
          def put(key, entry)
            @lock.synchronize { @entries[key] = entry }
          end
        end

        # Bodies as one JSON file per key in a directory, written atomically.
        class DiskBackend
          # @return [String]
          attr_reader :directory

          # @param directory [String] created when missing
          def initialize(directory)
            @directory = directory.to_s
            FileUtils.mkdir_p(@directory)
          end

          # @return [Hash, nil]
          def get(key)
            path = path_for(key)
            File.exist?(path) ? JSON.parse(File.read(path, encoding: Encoding::UTF_8)) : nil
          end

          # @return [void]
          def put(key, entry)
            path = path_for(key)
            tmp = "#{path}.#{Process.pid}.#{Thread.current.object_id}.tmp"
            File.write(tmp, JSON.generate(entry))
            File.rename(tmp, path)
          end

          private

          def path_for(key)
            raise ObjectError, "bad object key #{key.inspect}" unless key.to_s.match?(/\A[0-9a-f]+\z/)

            File.join(@directory, "#{key}.json")
          end
        end

        # @return [String] the name references to this store carry
        attr_reader :name

        # @param name [String]
        # @param backend [#get, #put]
        def initialize(name, backend)
          @name = name.to_s
          @backend = backend
        end

        # @return [ObjectStore] an in-memory store named +memory+
        def self.memory = new('memory', MemoryBackend.new)

        # @param directory [String]
        # @return [ObjectStore] a store in +directory+, named +disk+
        def self.disk(directory) = new('disk', DiskBackend.new(directory))

        # Redacts (when it is text) and stores +bytes+, returning its
        # reference. Storing the same body twice stores it once.
        #
        # @param bytes [String] the body, any encoding
        # @param media_type [String]
        # @param sensitivity [Symbol]
        # @param redactor [Redactor]
        # @return [ObjectRef]
        def put(bytes, media_type, sensitivity: Sensitivity::DEFAULT, redactor: Redactor.builtin)
          raw = bytes.to_s.b
          text = Observe.text_media?(media_type) ? raw.dup.force_encoding(Encoding::UTF_8) : nil
          text = nil if text && !text.valid_encoding?
          if text
            masked = redactor.mask(text).first
            body = masked.b
            entry = { 'media_type' => media_type.to_s, 'text' => masked }
            redacted = true
          else
            body = raw
            entry = { 'media_type' => media_type.to_s, 'hex' => raw.unpack1('H*') }
            redacted = false
            sensitivity = Sensitivity.max(sensitivity, :private)
          end
          sha = Digest::SHA256.hexdigest(body)
          @backend.put(sha, entry) if @backend.get(sha).nil?
          ObjectRef.new(sha256: sha, size: body.bytesize, media_type: media_type, storage: @name,
                        sensitivity: sensitivity, redacted: redacted)
        end

        # Reads +path+ now and stores its bytes, so later writes to the file
        # do not change the reference.
        #
        # @param path [String]
        # @return [ObjectRef]
        # @raise [ObjectError] when the file cannot be read; the message has
        #   the path masked, and the operating system's reason without it
        def freeze_file(path, media_type, sensitivity: Sensitivity::DEFAULT, redactor: Redactor.builtin)
          bytes = File.binread(path.to_s)
          put(bytes, media_type, sensitivity: sensitivity, redactor: redactor)
        rescue SystemCallError, IOError => e
          reason = e.is_a?(SystemCallError) ? e.class.new.message : 'read failed'
          raise ObjectError, "could not read #{redactor.mask(path.to_s).first}: #{reason}"
        end

        # @param object [ObjectRef]
        # @return [String, nil] the stored body (binary), or nil when this
        #   store does not have it
        # @raise [DamagedObjectError] when the stored body does not hash to the reference
        def get(object)
          entry = @backend.get(object.sha256)
          return nil if entry.nil?

          body = if entry['text'].is_a?(String) then entry['text'].b
                 elsif entry['hex'].is_a?(String) && entry['hex'].match?(/\A(?:[0-9a-fA-F]{2})*\z/)
                   [entry['hex']].pack('H*')
                 end
          raise DamagedObjectError, damaged(object) if body.nil? || Digest::SHA256.hexdigest(body) != object.sha256

          body
        end

        # @param object [ObjectRef]
        # @return [String, nil] the stored body as UTF-8 text, or nil when
        #   absent or not UTF-8
        def get_text(object)
          body = get(object)&.force_encoding(Encoding::UTF_8)
          body&.valid_encoding? ? body : nil
        end

        # @return [String]
        def inspect = "#<#{self.class.name} #{@name}>"

        private

        def damaged(object) = "object #{object.sha256} is damaged: its body does not match its sha256"
      end
    end
  end
end
