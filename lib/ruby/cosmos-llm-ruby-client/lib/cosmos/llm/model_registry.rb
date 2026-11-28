# frozen_string_literal: true

require 'json'
require 'cosmos/llm/model_info'
require 'cosmos/llm/model_registry/loading'
require 'cosmos/llm/model_registry/lookup'

module Cosmos
  module Llm
    # Every model the client knows about, as {ModelInfo} values: limits,
    # capabilities and prices, with lookup by id or alias.
    #
    # The data starts from a snapshot built from models.dev
    # ({ModelsDev}, +rake models:refresh+). The canonical file belongs to the
    # Rust crate +cosmos-llm-rust+ ({SNAPSHOT_PATH}), whose +ModelInfo+ reads
    # the same entries. A user file ({Loading#override_paths}) is laid over
    # it, and {#register} / {#price} change entries in code. {#refresh!}
    # replaces a provider's entries with its live model list.
    #
    # {Cosmos::Llm.model_registry} is the shared instance.
    #
    # @example
    #   registry = Cosmos::Llm.model_registry
    #   info = registry.find('claude-sonnet-4-5')
    #   info.provider            # => "anthropic"
    #   info.context_window      # => 200000
    #   registry.find('claude-sonnet-4-5', provider: :openrouter).id # => "anthropic/claude-sonnet-4.5"
    #   info.estimate_cost(usage) # => Cost
    class ModelRegistry
      include Enumerable
      include Lookup
      extend Loading

      # @see Loading::SNAPSHOT_VERSION
      SNAPSHOT_VERSION = Loading::SNAPSHOT_VERSION
      # @see Loading::SNAPSHOT_PATH
      SNAPSHOT_PATH = Loading::SNAPSHOT_PATH
      # @see Loading::BUNDLED_PATH
      BUNDLED_PATH = Loading::BUNDLED_PATH

      # Guards the first load of {Cosmos::Llm.model_registry}.
      SHARED_LOCK = Mutex.new

      # What {#refresh!} lists a provider's models with: +Cosmos::Llm.models+,
      # which goes through the egress policy.
      DEFAULT_FETCH = ->(slug) { Cosmos::Llm.models(slug.to_sym) }

      # @return [Hash{String => Hash{String => String}}] alias name => provider => id
      attr_reader :aliases

      # @param models [Array<ModelInfo, Hash>]
      # @param aliases [Hash{String => Hash{String => String}}] alias name =>
      #   provider slug => that provider's id
      def initialize(models = [], aliases: {})
        @lock = Mutex.new
        @aliases = {}.freeze
        add_aliases(aliases)
        @index = build_index(models.map { |m| ModelInfo.coerce(m) })
      end

      # Yields every entry.
      #
      # @yield [ModelInfo]
      def each(&) = models.each(&)

      # @return [Array<ModelInfo>]
      def models = @index.models

      # @return [Integer]
      def size = models.size

      # @return [Array<String>] provider slugs with at least one entry
      def providers = models.filter_map(&:provider).uniq.sort

      # Finds a model by id or alias.
      #
      # In order: the exact id; an alias (which gives that provider's own
      # id); the id normalized ({Loading#normalize}: case, dots, vendor
      # prefix); and the longest entry the id extends at a +-+ boundary, so
      # dated variants (+claude-haiku-4-5-20991231+) find their family's
      # entry, as the Rust +ModelInfo::builtin+ does. A match of the last two
      # kinds is returned with the id asked for.
      #
      # When several providers match, the first in
      # {Lookup::PROVIDER_PREFERENCE} wins, so a bare name resolves to the
      # lab that makes the model before an aggregator.
      #
      # @param id [String]
      # @param provider [Symbol, String, nil] only this provider's entries
      #   (and user entries tied to no provider)
      # @return [ModelInfo, nil]
      def find(id, provider: nil)
        id = id.to_s
        id.empty? ? nil : lookup(@index, id, provider&.to_s)
      end
      alias [] find

      # {#find} on +provider+, else on any provider.
      #
      # @param id [String]
      # @param provider [Symbol, String, nil]
      # @return [ModelInfo, nil]
      def find_any(id, provider: nil)
        (provider && find(id, provider: provider)) || find(id)
      end

      # Whether a model has a capability.
      #
      # @param id [String]
      # @param capability [Symbol] see {ModelInfo#supports?}
      # @param provider [Symbol, String, nil]
      # @return [Boolean, nil] nil when the model is unknown
      def supports?(id, capability, provider: nil)
        find(id, provider: provider)&.supports?(capability)
      end

      # @param provider [Symbol, String]
      # @return [Array<ModelInfo>] the provider's entries
      def for_provider(provider)
        slug = provider.to_s
        models.select { |m| m.provider == slug }
      end

      # Entries with every capability given.
      #
      # @param capabilities [Array<Symbol>]
      # @param provider [Symbol, String, nil]
      # @return [Array<ModelInfo>]
      def supporting(*capabilities, provider: nil)
        pool = provider ? for_provider(provider) : models
        pool.select { |m| capabilities.all? { |cap| m.supports?(cap) } }
      end

      # Adds an entry, or lays fields over an existing one. An entry with a
      # provider changes that provider's entry of the same id. One without
      # a provider changes every entry with that id, or, when there is
      # none, is added for any provider (a local or proxied model).
      #
      # @param info [ModelInfo, Hash] partial hashes are fine:
      #   +{ id: 'my-model', context_window: 32_768 }+
      # @return [self]
      def register(info)
        fields = info.is_a?(ModelInfo) ? info.to_h : info.transform_keys(&:to_s)
        @lock.synchronize { @index = build_index(registered(models, fields)) }
        self
      end

      # Sets prices for a model, as ruby_llm's +config.price+. Prices not
      # given keep their value.
      #
      # @param id [String]
      # @param provider [Symbol, String, nil] see {#register}
      # @param prices [Hash] +input:+, +output:+, +cache_read:+, +cache_write:+
      #   in US dollars per million tokens
      # @return [self]
      def price(id, provider: nil, **prices)
        register({ 'id' => id, 'provider' => provider&.to_s, 'pricing' => prices }.compact)
      end

      # Lays a user file over the registry: +{ "models": [...], "aliases":
      # {...} }+ or a bare list of model hashes, each applied with
      # {#register}.
      #
      # @param path [String]
      # @return [self]
      def load_overrides(path)
        data = JSON.parse(File.read(path))
        data = { 'models' => data } if data.is_a?(Array)
        data.fetch('models', []).each { |entry| register(entry) }
        @lock.synchronize { add_aliases(data.fetch('aliases', {})) }
        self
      end

      # Replaces each provider's entries with its live model list. Ids
      # already known keep their data; new ids are filled from the entry
      # they extend (see {#find}), or carry only the id. A provider whose
      # list fails, or comes back empty, keeps its previous entries.
      #
      # @param providers [Array<Symbol, String>] defaults to {#providers}
      # @param fetch [#call] provider slug => model ids
      # @return [Hash{String => Integer, Exception}] per provider, the number
      #   of entries now listed, or the error that kept the old ones
      def refresh!(providers: self.providers, fetch: DEFAULT_FETCH)
        providers.map(&:to_s).to_h { |slug| [slug, refresh_provider(slug, fetch)] }
      end

      # The snapshot shape, readable by {Loading#from_h}.
      #
      # @return [Hash]
      def to_h
        { 'v' => SNAPSHOT_VERSION, 'aliases' => aliases, 'models' => models.map(&:to_h) }
      end

      private

      def add_aliases(aliases)
        merged = @aliases.dup
        aliases.each do |name, ids|
          key = alias_key(name)
          merged[key] = (merged[key] || {}).merge(ids.to_h { |slug, id| [slug.to_s, id.to_s] }).freeze
        end
        @aliases = merged.freeze
      end

      def registered(list, fields)
        hit = entry_matcher(fields)
        return [*list, ModelInfo.from_h(fields)] if list.none?(&hit)

        list.map { |m| hit.call(m) ? m.merge(fields) : m }
      end

      def entry_matcher(fields)
        id = fields.fetch('id').to_s
        provider = fields['provider']&.to_s
        ->(m) { m.id == id && (provider.nil? || m.provider == provider) }
      end

      def refresh_provider(slug, fetch)
        ids = Array(fetch.call(slug)).map(&:to_s).uniq
        return RuntimeError.new("#{slug} listed no models") if ids.empty?

        @lock.synchronize { @index = build_index(models.reject { |m| m.provider == slug } + live_entries(slug, ids)) }
        ids.size
      rescue StandardError => e
        e
      end

      def live_entries(slug, ids)
        known = for_provider(slug).to_h { |m| [m.id, m] }
        ids.map { |id| known[id] || live_entry(slug, id) }
      end

      def live_entry(slug, id)
        index = @index
        (by_prefix(index, candidates(index.models, slug), id) || ModelInfo.new(id: id)).merge(id: id, provider: slug)
      end
    end
  end
end

module Cosmos
  # Access to the shared {Llm::ModelRegistry}.
  module Llm
    class << self
      # The registry of the current context
      # ({Cosmos::Llm.current_configuration}): the shared one
      # ({shared_model_registry}) unless that context has its own
      # ({Configuration#model_registry}).
      #
      # @return [ModelRegistry]
      def model_registry = current_configuration.model_registry

      # The shared {ModelRegistry}, loaded on first use from the snapshot and
      # the user override files.
      #
      # @return [ModelRegistry]
      def shared_model_registry
        @model_registry || ModelRegistry::SHARED_LOCK.synchronize { @model_registry ||= ModelRegistry.load }
      end

      # Replaces the shared registry (nil reloads it on next use).
      #
      # @param registry [ModelRegistry, nil]
      attr_writer :model_registry

      # Looks a model up in {model_registry}.
      #
      # @param id [String] an id or alias
      # @param provider [Symbol, String, nil]
      # @return [ModelInfo, nil]
      def model_info(id, provider: nil) = model_registry.find(id, provider: provider)
    end
  end
end
