# frozen_string_literal: true

module Cosmos
  module Llm
    class ModelRegistry
      # The steps of {ModelRegistry#find}. Each takes the {Index} the lookup
      # started with, so a concurrent {ModelRegistry#register} or
      # {ModelRegistry#refresh!} cannot change the data halfway through.
      #
      # @api private
      module Lookup
        # The entries and their normalized ids, swapped in as one value.
        Index = Struct.new(:models, :norm, :by_norm)

        # Tie-break when an id or alias is offered by several providers: the
        # labs that make the models first, then hosts, then aggregators, then
        # user entries tied to no provider.
        PROVIDER_PREFERENCE = %w[openai anthropic google mistral cohere deepseek xai perplexity groq together
                                 fireworks isoquant azureopenai openrouter opencode huggingface].freeze

        private

        def build_index(list)
          norm = {}.compare_by_identity
          list.each { |m| norm[m] = ModelRegistry.normalize(m.id) }
          Index.new(list.freeze, norm.freeze, list.group_by { |m| norm[m] }.freeze).freeze
        end

        def lookup(index, id, slug)
          pool = slug ? candidates(index.models, slug) : index.models
          exact(pool, id) || by_alias(index, id, slug) || normalized(index, pool, id) || by_prefix(index, pool, id)
        end

        # Alias names match ignoring case and dots, but not a vendor prefix:
        # +openai/gpt-4o+ is an id, not the name +gpt-4o+.
        def alias_key(name) = name.to_s.downcase.tr('.', '-')

        def candidates(list, slug) = list.select { |m| m.provider.nil? || m.provider == slug }

        def preferred(list)
          list.min_by.with_index { |m, i| [PROVIDER_PREFERENCE.index(m.provider) || PROVIDER_PREFERENCE.size, i] }
        end

        def exact(pool, id) = preferred(pool.select { |m| m.id == id })

        def by_alias(index, id, slug)
          ids = aliases[alias_key(id)] or return nil
          ids = ids.slice(slug) if slug
          preferred(ids.filter_map do |provider, pid|
            index.by_norm.fetch(ModelRegistry.normalize(pid), []).find { |m| m.provider == provider && m.id == pid }
          end)
        end

        def normalized(index, pool, id)
          hits = index.by_norm[ModelRegistry.normalize(id)] or return nil
          preferred(hits & pool)&.merge(id: id)
        end

        def by_prefix(index, pool, id)
          wanted = ModelRegistry.normalize(id)
          hits = pool.select { |m| extends?(wanted, index.norm[m]) }.group_by { |m| index.norm[m].length }
          longest = hits.max_by(&:first) or return nil
          preferred(longest.last).merge(id: id)
        end

        def extends?(wanted, key) = wanted.start_with?(key) && wanted[key.length] == '-'
      end
    end
  end
end
