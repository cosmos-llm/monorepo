# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module HumanInput
      # The ids of the current run, conversation and project, which a
      # {CacheKey} takes according to the request's +scope+. Mirrors the
      # Rust +ScopeIds+.
      #
      # @example
      #   ids = Cosmos::Llm::HumanInput::ScopeIds.new(run: 'r1', conversation: 'c1', project: '/repo')
      #   ids.id(:project) # => "/repo"
      ScopeIds = Data.define(:run, :conversation, :project) do
        def initialize(run: '', conversation: '', project: '')
          super(run: run.to_s, conversation: conversation.to_s, project: project.to_s)
        end

        # @param scope [Symbol] +:run+, +:conversation+ or +:project+
        # @return [String]
        def id(scope) = public_send(scope.to_sym)

        # @param hash [Hash]
        # @return [ScopeIds]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_sym)
          new(run: hash[:run], conversation: hash[:conversation], project: hash[:project])
        end

        # @return [Hash] string keys
        def to_h = { 'run' => run, 'conversation' => conversation, 'project' => project }
      end

      # Where a cached answer lives: +(scope, scope_id, key, schema_digest)+.
      # A changed schema is a different key, so an old answer no longer
      # matches. Mirrors the Rust +CacheKey+.
      CacheKey = Data.define(:scope, :scope_id, :key, :schema_digest) do
        def initialize(scope:, scope_id:, key:, schema_digest:)
          super(scope: scope.to_sym, scope_id: scope_id.to_s, key: key.to_s, schema_digest: schema_digest.to_s)
        end

        # The key for +request+ under +ids+.
        #
        # @param request [HumanInputRequest]
        # @param ids [ScopeIds]
        # @return [CacheKey]
        def self.for_request(request, ids)
          new(scope: request.scope, scope_id: ids.id(request.scope), key: request.cache_key,
              schema_digest: request.schema_digest)
        end

        # @param hash [Hash]
        # @return [CacheKey]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          new(scope: hash.fetch('scope'), scope_id: hash.fetch('scope_id'), key: hash.fetch('key'),
              schema_digest: hash.fetch('schema_digest'))
        end

        # @return [Hash] string keys, in the Rust serde shape
        def to_h = { 'scope' => scope.to_s, 'scope_id' => scope_id, 'key' => key, 'schema_digest' => schema_digest }
      end

      # An answer cache in memory, for the life of the process. Any object
      # with +get(CacheKey)+ and +put(CacheKey, values)+ serves as a cache
      # (a database table, Redis); only answers a person gave are stored.
      # Thread-safe.
      #
      # @example
      #   cache = Cosmos::Llm::HumanInput::MemoryAnswerCache.new
      #   chat.with_human_input(cache: cache, project: '/repo')
      class MemoryAnswerCache
        # @param entries [Hash{CacheKey=>Object}] an earlier session's answers
        def initialize(entries = {})
          @entries = entries.dup
          @lock = Mutex.new
        end

        # @param key [CacheKey]
        # @return [Object, nil] the values stored under +key+
        def get(key) = @lock.synchronize { @entries[key] }

        # @param key [CacheKey]
        # @param values [Object]
        # @return [void]
        def put(key, values)
          @lock.synchronize { @entries[key] = JSON.parse(JSON.generate(values)).freeze }
        end

        # @return [Integer]
        def size = @lock.synchronize { @entries.size }

        # @return [Boolean]
        def empty? = size.zero?
      end
    end
  end
end
