# frozen_string_literal: true

require 'json'
require 'cosmos/llm/cost'
require 'cosmos/llm/media/capability'

module Cosmos
  module Llm
    # What the client knows about one model: limits, capabilities, prices.
    #
    # Mirrors the Rust +ModelInfo+ (+lib/rust/cosmos-llm-rust/src/model.rs+)
    # and shares its field names, so both read the same snapshot file
    # ({ModelRegistry::SNAPSHOT_PATH}). The Ruby side carries a few more
    # fields from models.dev, which the Rust reader ignores:
    #
    # - +id+, +provider+: the id as the provider spells it, and our provider
    #   slug (+"openai"+, +"anthropic"+, ...). +provider+ is nil for a user
    #   entry that applies to any provider.
    # - +name+, +family+: display name and model family (+"claude-sonnet"+).
    # - +kind+: +"chat"+ or +"embedding"+.
    # - +context_window+, +max_input_tokens+, +max_output_tokens+: limits in
    #   tokens. +max_input_tokens+ is set only where the provider caps input
    #   below the window.
    # - +supports_tools+, +supports_images+, +supports_reasoning+,
    #   +supports_prompt_cache+, +supports_structured_output+: capability
    #   flags. +supports_structured_output+ is nil when the source did not
    #   say, so a caller can tell "no" (false) from "not stated" (nil); see
    #   {Provider#structured_output?}.
    # - +modalities+: +{ 'input' => [...], 'output' => [...] }+.
    # - +media+: what a media generation model accepts (durations, sizes,
    #   ...), a {Media::MediaCapability} for {Media::MediaRequest#snap}, or
    #   nil for a model nobody has described as one. The Rust +media+ field.
    # - +reasoning_options+: how reasoning is requested, as models.dev lists
    #   it (+[{ 'type' => 'effort', 'values' => [...] }]+).
    # - +knowledge_cutoff+, +status+ (+"deprecated"+, +"beta"+, or nil).
    # - +pricing+: a {Pricing}, or nil when no price is known.
    #
    # Unknown limits are nil. Flags of a model nobody described are false,
    # so, as in Rust, check +context_window+ to tell "cannot" from "not
    # known". Every field but +id+ has a default.
    #
    # @example
    #   info = Cosmos::Llm::ModelInfo.new(id: 'my-local-model', context_window: 32_768, supports_tools: true)
    #   info.supports?(:tools)     # => true
    #   info.max_output_tokens     # => nil
    ModelInfo = Data.define(:id, :provider, :name, :family, :kind, :context_window, :max_input_tokens,
                            :max_output_tokens, :supports_tools, :supports_images, :supports_reasoning,
                            :supports_prompt_cache, :supports_structured_output, :modalities, :reasoning_options,
                            :knowledge_cutoff, :status, :pricing, :media) do
      def initialize(**fields)
        fields = ModelInfo::DEFAULTS.merge(fields)
        super(**fields, id: fields[:id].to_s, provider: fields[:provider]&.to_s, kind: fields[:kind].to_s,
                        modalities: ModelInfo.modalities(fields[:modalities]),
                        reasoning_options: ModelInfo.frozen_json(fields[:reasoning_options] || []),
                        pricing: Pricing.coerce(fields[:pricing]),
                        media: Media::MediaCapability.coerce(fields[:media]))
      end

      # @param hash [Hash] string or symbol keys; unknown keys are ignored
      # @return [ModelInfo]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_sym)
        new(**hash.slice(*members))
      end

      # @param value [ModelInfo, Hash]
      # @return [ModelInfo]
      def self.coerce(value) = value.is_a?(ModelInfo) ? value : from_h(value)

      # @api private
      def self.modalities(value)
        value = (value || {}).transform_keys(&:to_s)
        frozen_json('input' => value['input'] || [], 'output' => value['output'] || [])
      end

      # @api private
      def self.frozen_json(value) = JSON.parse(JSON.generate(value), freeze: true)

      # The snapshot shape: string keys, with nil, false and empty fields
      # left out (the Rust reader defaults them), and +kind+ left out when
      # it is +"chat"+.
      #
      # @return [Hash]
      def to_h
        hash = members.to_h { |m| [m.to_s, plain(m)] }
        hash.delete('kind') if kind == 'chat'
        hash.reject { |k, v| ModelInfo::BLANK.include?(v) && !(k == 'supports_structured_output' && v == false) }
      end

      # This entry with +fields+ laid over it. A +pricing+ hash is merged
      # into the existing prices, so one price can be changed alone.
      #
      # @param fields [Hash] string or symbol keys
      # @return [ModelInfo]
      def merge(fields)
        fields = fields.transform_keys(&:to_sym).slice(*ModelInfo.members)
        fields[:pricing] = merged_pricing(fields[:pricing]) if fields.key?(:pricing)
        ModelInfo.new(**members.to_h { |m| [m, public_send(m)] }.merge(fields))
      end

      # @return [Array<String>] input modalities (+"text"+, +"image"+, +"pdf"+, +"audio"+, ...)
      def input_modalities = modalities['input']

      # @return [Array<String>] output modalities
      def output_modalities = modalities['output']

      # Whether +modality+ is an output, ignoring case (the Rust
      # +Modalities::outputs+).
      #
      # @param modality [String, Symbol] +"image"+, +"video"+, +"audio"+, ...
      # @return [Boolean]
      def outputs?(modality) = output_modalities.any? { |m| m.casecmp?(modality.to_s) }

      # @return [Array<Symbol>] the capabilities {#supports?} answers true for
      def capabilities
        ModelInfo::CAPABILITIES.keys.select { |cap| supports?(cap) }
      end

      # Whether the model has a capability. Accepts the names ruby_llm uses
      # too: +:function_calling+, +:vision+, +:thinking+, +:caching+.
      #
      # @param capability [Symbol, String] +:tools+, +:images+, +:reasoning+,
      #   +:prompt_cache+, +:structured_output+, +:embedding+, +:pdf+, +:audio+
      # @return [Boolean]
      # @raise [ArgumentError] for a capability it does not know
      def supports?(capability)
        cap = capability.to_sym
        cap = ModelInfo::CAPABILITY_ALIASES.fetch(cap, cap)
        check = ModelInfo::CAPABILITIES.fetch(cap) { raise ArgumentError, "unknown capability #{capability.inspect}" }
        check.is_a?(Symbol) ? public_send(check) == true : input_modalities.include?(check)
      end

      # Estimates what +usage+ cost at this model's list prices, as the Rust
      # +ModelInfo::estimate_cost+. A figure the provider charged is
      # {Usage#cost}; keep the two apart.
      #
      # @param usage [Usage, Hash]
      # @return [Cost, nil] nil when the model has no price
      def estimate_cost(usage) = Cost.for(usage, pricing)

      # How to read {#estimate_cost}, as the Rust
      # +ModelInfo::estimate_cost_status+: available when the model has a
      # price, otherwise unpriced (+:no_pricing+). An unpriced model is
      # unknown, never free.
      #
      # @param _usage [Usage, Hash, nil]
      # @return [CostStatus]
      def estimate_cost_status(_usage = nil) = Cost.status_for(pricing)

      # @return [Boolean] whether this is an embedding model (+kind: "embedding"+)
      def embedding? = kind == 'embedding'

      # @return [Boolean] whether anything beyond the id is known
      def known? = !context_window.nil? || !pricing.nil?

      private

      # A member's value in the snapshot shape: nested IRs as hashes.
      def plain(member)
        value = public_send(member)
        value.is_a?(Pricing) || value.is_a?(Media::MediaCapability) ? value.to_h : value
      end

      def merged_pricing(value)
        value.is_a?(Hash) && pricing ? pricing.to_h.merge(value.transform_keys(&:to_s)) : value
      end
    end

    # Field defaults for {ModelInfo}.
    ModelInfo::DEFAULTS = {
      provider: nil, name: nil, family: nil, kind: 'chat', context_window: nil, max_input_tokens: nil,
      max_output_tokens: nil, supports_tools: false, supports_images: false, supports_reasoning: false,
      supports_prompt_cache: false, supports_structured_output: nil, modalities: nil, reasoning_options: nil,
      knowledge_cutoff: nil, status: nil, pricing: nil, media: nil
    }.freeze

    # Field values {ModelInfo#to_h} leaves out: the Rust reader defaults them.
    ModelInfo::BLANK = [nil, false, [], {}, { 'input' => [], 'output' => [] }].freeze

    # Each capability: the flag that answers it, or the input modality.
    ModelInfo::CAPABILITIES = {
      tools: :supports_tools, images: :supports_images, reasoning: :supports_reasoning,
      prompt_cache: :supports_prompt_cache, structured_output: :supports_structured_output,
      embedding: :embedding?, pdf: 'pdf', audio: 'audio'
    }.freeze

    # Other names for {ModelInfo::CAPABILITIES}.
    ModelInfo::CAPABILITY_ALIASES = {
      function_calling: :tools, tool_call: :tools, vision: :images, image: :images, thinking: :reasoning,
      caching: :prompt_cache, cache: :prompt_cache, json_schema: :structured_output, schema: :structured_output,
      embeddings: :embedding, embed: :embedding
    }.freeze
  end
end
