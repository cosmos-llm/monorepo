# frozen_string_literal: true

require 'json'
require 'cosmos/llm/model_info'

module Cosmos
  module Llm
    class ModelRegistry
      # Builds the registry snapshot from the models.dev catalog
      # (+https://models.dev/api.json+), keeping only the providers this
      # gem has and only chat and embedding models.
      #
      # {.convert} is pure: it takes the parsed catalog and returns the
      # snapshot hash, so it is tested on a fixture. Fetching is the
      # +models:refresh+ rake task's job.
      #
      # Aliases come from models.dev's +canonical_model_id+: every provider
      # entry that shares one canonical id is listed under that id's model
      # part, so +"claude-sonnet-4-5"+ resolves to OpenRouter's
      # +"anthropic/claude-sonnet-4.5"+ as well as Anthropic's own id. A
      # first-party entry without a canonical id is its own canonical id.
      module ModelsDev
        # Where the catalog is published.
        URL = 'https://models.dev/api.json'

        # models.dev provider id => our provider slug.
        PROVIDERS = {
          'openai' => 'openai', 'anthropic' => 'anthropic', 'google' => 'google', 'mistral' => 'mistral',
          'cohere' => 'cohere', 'deepseek' => 'deepseek', 'xai' => 'xai', 'perplexity' => 'perplexity',
          'groq' => 'groq', 'togetherai' => 'together', 'fireworks-ai' => 'fireworks', 'isoquant' => 'isoquant',
          'azure' => 'azureopenai', 'openrouter' => 'openrouter', 'opencode' => 'opencode',
          'huggingface' => 'huggingface'
        }.freeze

        # Providers whose own ids are canonical (they make the models).
        FIRST_PARTY = %w[openai anthropic google mistral cohere deepseek xai].freeze

        # models.dev +type+ values kept, and the {ModelInfo#kind} they become.
        # Image, speech and video models wait for -1085 / -1086.
        KINDS = { nil => 'chat', 'chat' => 'chat', 'embedding' => 'embedding' }.freeze

        module_function

        # @param catalog [Hash] the parsed +api.json+
        # @param generated_at [String] recorded in the snapshot
        # @return [Hash] the snapshot: +v+, +source+, +generated_at+,
        #   +aliases+ and +models+ (ModelInfo hashes), sorted
        def convert(catalog, generated_at:)
          entries = PROVIDERS.flat_map do |source, slug|
            (catalog.dig(source, 'models') || {}).values.filter_map { |raw| entry(raw, slug) }
          end
          models = entries.map(&:first).sort_by { |m| [m.provider, m.id] }
          { 'v' => ModelRegistry::SNAPSHOT_VERSION, 'source' => URL, 'generated_at' => generated_at,
            'aliases' => aliases(entries), 'models' => models.map(&:to_h) }
        end

        # @return [Array(ModelInfo, String), nil] the entry and its
        #   canonical id, or nil for a kind we do not keep
        def entry(raw, slug)
          return nil unless KINDS.key?(raw['type'])

          kind = KINDS[raw['type']]
          info = ModelInfo.new(**fields(raw, kind), id: raw['id'], provider: slug, kind: kind)
          canonical = raw['canonical_model_id'] || ("#{slug}/#{raw['id']}" if FIRST_PARTY.include?(slug))
          [info, canonical]
        end

        # @api private
        def fields(raw, kind)
          { name: raw['name'], family: raw['family'], modalities: raw['modalities'],
            reasoning_options: raw['reasoning_options'], knowledge_cutoff: raw['knowledge'], status: raw['status'],
            pricing: pricing(raw['cost'], kind) }.merge(limits(raw['limit'] || {}), flags(raw))
        end

        # @api private
        def limits(limit)
          { context_window: positive(limit['context']), max_input_tokens: positive(limit['input']),
            max_output_tokens: positive(limit['output']) }
        end

        # @api private
        def flags(raw)
          { supports_tools: raw['tool_call'] == true, supports_reasoning: raw['reasoning'] == true,
            supports_images: (raw.dig('modalities', 'input') || []).include?('image'),
            supports_structured_output: raw.key?('structured_output') ? raw['structured_output'] == true : nil,
            supports_prompt_cache: !raw.dig('cost', 'cache_read').nil? }
        end

        # @api private
        def positive(value) = value.is_a?(Integer) && value.positive? ? value : nil

        # Prices in US dollars per million tokens. An embedding has no
        # output, so its output price is 0; a chat model needs both.
        #
        # @api private
        def pricing(cost, kind)
          return nil unless cost.is_a?(Hash)

          prices = cost.slice('input', 'output', 'cache_read', 'cache_write').compact
          prices['output'] ||= 0 if kind == 'embedding'
          prices.key?('input') && prices.key?('output') ? prices.transform_values(&:to_f) : nil
        end

        # @api private
        def aliases(entries)
          groups = Hash.new { |h, k| h[k] = {} }
          entries.each { |info, canonical| add_alias(groups, canonical, info) if canonical }
          groups.reject { |name, ids| ids.values.all?(name) }.sort.to_h { |name, ids| [name, ids.sort.to_h] }
        end

        # Keeps the shortest of a provider's ids for one canonical model.
        #
        # @api private
        def add_alias(groups, canonical, info)
          ids = groups[canonical.split('/', 2).last.downcase]
          current = ids[info.provider]
          ids[info.provider] = info.id if current.nil? || info.id.length < current.length
        end

        # The snapshot as JSON with one model or alias per line, so a
        # refresh diffs line by line.
        #
        # @param snapshot [Hash]
        # @return [String]
        def dump(snapshot)
          head = snapshot.except('aliases', 'models').map { |k, v| "  #{JSON.generate(k)}: #{JSON.generate(v)}" }
          aliases = snapshot.fetch('aliases').map { |k, v| "    #{JSON.generate(k)}: #{JSON.generate(v)}" }
          models = snapshot.fetch('models').map { |m| "    #{JSON.generate(m)}" }
          "{\n#{head.join(",\n")},\n  \"aliases\": {\n#{aliases.join(",\n")}\n  },\n" \
            "  \"models\": [\n#{models.join(",\n")}\n  ]\n}\n"
        end
      end
    end
  end
end
