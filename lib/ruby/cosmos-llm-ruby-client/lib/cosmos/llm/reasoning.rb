# frozen_string_literal: true

require 'cosmos/llm/errors'

module Cosmos
  module Llm
    # How much the model should reason before it answers: the
    # +CompletionRequest#reasoning+ field.
    #
    # Mirrors the Rust +Reasoning+, a tagged enum, so {#to_h} / {.from_h}
    # read and write the same JSON
    # (+lib/rust/cosmos-llm-rust/tests/golden/reasoning*.json+):
    #
    # - +{"type": "off"}+: send nothing, so the model's own default applies;
    # - +{"type": "effort", "effort": "high"}+: provider-neutral effort;
    # - +{"type": "budget", "tokens": 8192}+: an explicit thinking budget.
    #
    # Ruby-only additions, written only when used (the Rust reader rejects
    # them, so keep them out of shared fixtures):
    #
    # - +{"type": "default"}+: whatever the model registry lists for the
    #   model, resolved when the request is sent ({#resolve}). A chat that
    #   switches model resolves it again for the new one.
    # - efforts +xhigh+ and +max+, which Anthropic and some OpenAI models take;
    # - +display+: +:summarized+ or +:omitted+, whether reasoning text comes
    #   back (Anthropic +thinking.display+, Gemini +includeThoughts+,
    #   OpenRouter +reasoning.exclude+).
    #
    # Each protocol lowers it: Anthropic +thinking+ (adaptive with
    # +output_config.effort+ on Claude 4.6 and later, +budget_tokens+ before),
    # chat completions +reasoning_effort+ (OpenRouter +reasoning+), Gemini
    # +thinkingConfig+.
    #
    # @example
    #   Cosmos::Llm::Reasoning.effort(:high).to_h # => { 'type' => 'effort', 'effort' => 'high' }
    #   Cosmos::Llm::Reasoning.coerce(2048)       # => budget of 2048 tokens
    Reasoning = Data.define(:type, :effort, :tokens, :display) do
      def initialize(type:, effort: nil, tokens: nil, display: nil)
        type = Reasoning.pick(type, Reasoning::TYPES, 'reasoning type')
        raise ArgumentError, 'an effort reasoning needs an effort' if type == :effort && effort.nil?
        if type == :budget && !tokens.to_i.positive?
          raise ArgumentError, 'a budget reasoning needs a positive token count'
        end

        super(type: type, effort: (Reasoning.pick(effort, Reasoning::EFFORTS, 'reasoning effort') if type == :effort),
              tokens: (Integer(tokens) if type == :budget),
              display: Reasoning.pick(display, Reasoning::DISPLAYS, 'thinking display'))
      end

      # @api private
      def self.pick(value, allowed, what)
        return nil if value.nil?

        sym = value.to_s.to_sym
        return sym if allowed.include?(sym)

        raise ArgumentError, "unknown #{what} #{value.inspect} (expected one of #{allowed.join(', ')})"
      end

      # @return [Reasoning] no reasoning requested
      def self.off = new(type: :off)

      # @return [Reasoning] provider-neutral effort
      def self.effort(level, display: nil) = new(type: :effort, effort: level, display: display)

      # @return [Reasoning] an explicit thinking budget, in tokens
      def self.budget(tokens, display: nil) = new(type: :budget, tokens: tokens, display: display)

      # @return [Reasoning] the registry's default for the model
      def self.default(display: nil) = new(type: :default, display: display)

      # Coerces the forms callers write:
      #
      # - +nil+: nil (no setting);
      # - +false+ / +:off+: {.off}; +true+ / +:default+: {.default};
      # - an effort name (+:high+, +'low'+): {.effort};
      # - an Integer: {.budget};
      # - a {Reasoning}, or its hash (+{type: 'effort', effort: 'high'}+);
      # - ruby_llm's keywords: +{effort: :high}+, +{budget: 4096}+, either
      #   with +display:+, or +{display: :summarized}+ alone (the default
      #   reasoning, shown).
      #
      # @param value [Object]
      # @return [Reasoning, nil]
      # @raise [ArgumentError] for anything else
      def self.coerce(value)
        found = recognize(value)
        return found unless found == :unrecognized

        raise ArgumentError, "not a reasoning setting: #{value.inspect}"
      end

      # Like {.coerce}, but returns +:unrecognized+ instead of raising, so a
      # caller can tell an IR value from a provider's own field of the same
      # name (Anthropic's +thinking: {type: 'enabled', ...}+).
      #
      # @api private
      def self.recognize(value)
        return value if value.nil? || value.is_a?(Reasoning)

        coercer = Reasoning::COERCERS.find { |klass, _| value.is_a?(klass) }&.last
        coercer ? public_send(coercer, value) : :unrecognized
      rescue ArgumentError
        :unrecognized
      end

      # @api private
      def self.from_name(value)
        sym = value.to_s.to_sym
        return off if %i[off none false].include?(sym)
        return default if %i[default true].include?(sym)

        effort(sym)
      end

      # @api private
      def self.from_hash(hash)
        hash = hash.transform_keys(&:to_s)
        return from_h(hash) if hash.key?('type')
        return :unrecognized unless hash.any? && (hash.keys - %w[effort budget display]).empty?

        from_keywords(*hash.values_at('effort', 'budget', 'display'))
      end

      # @api private
      def self.from_keywords(effort, tokens, display)
        raise ArgumentError, 'give effort or budget, not both' if effort && tokens
        return budget(tokens, display: display) if tokens
        return self.effort(effort, display: display) if effort

        default(display: display)
      end

      # Reads the tagged hash.
      #
      # @param hash [Hash] string or symbol keys
      # @return [Reasoning]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(type: hash['type'], effort: hash['effort'], tokens: hash['tokens'], display: hash['display'])
      end

      # @return [Hash] the tagged shape, string keys, unset fields left out
      def to_h
        { 'type' => type.to_s, 'effort' => effort&.to_s, 'tokens' => tokens, 'display' => display&.to_s }.compact
      end

      def to_json(*args) = to_h.to_json(*args)

      # @return [Boolean] whether any reasoning is asked for
      def on? = type != :off

      # The effort level nearest to this setting: the effort itself, or the
      # one a budget falls in (Rust +ReasoningEffort::from_budget+). Nil for
      # {.off}; +:medium+ for an unresolved {.default}.
      #
      # @return [Symbol, nil]
      def nearest_effort
        case type
        when :effort then effort
        when :budget then Reasoning.effort_for_budget(tokens)
        when :default then :medium
        end
      end

      # A thinking budget for this setting: the budget itself, or the one an
      # effort maps to (Rust +ReasoningEffort::anthropic_budget+). Nil for
      # {.off}.
      #
      # @return [Integer, nil]
      def budget_tokens
        case type
        when :budget then tokens
        when :effort, :default then Reasoning::BUDGETS.fetch(nearest_effort)
        end
      end

      # @api private
      def self.effort_for_budget(tokens)
        case tokens
        when 0..1024 then :minimal
        when 1025..4096 then :low
        when 4097..16_384 then :medium
        else :high
        end
      end

      # A copy that a model described by +info+ can take, following its
      # registry entry's +reasoning_options+ (as models.dev lists them; see
      # {ReasoningOptions}). An entry with +supports_reasoning: false+
      # raises {ConfigurationError} for anything but {.off}: the request
      # would come back as a 400. An unknown model (+info+ nil) gets the
      # setting as it is, apart from {.default}, which becomes +:medium+.
      #
      # @param info [ModelInfo, nil]
      # @param model [String, nil] for the error message
      # @return [Reasoning]
      # @raise [ConfigurationError]
      def resolve(info, model: nil)
        return self if type == :off
        return (type == :default ? with(type: :effort, effort: :medium) : self) if info.nil?

        unless info.supports_reasoning
          raise ConfigurationError, "model #{model || info.id} does not support reasoning; " \
                                    'remove with_thinking / reasoning or choose another model'
        end

        ReasoningOptions.new(info.reasoning_options).apply(self)
      end
    end

    # Reasoning types, efforts (weakest first) and thinking displays.
    Reasoning::TYPES = %i[off effort budget default].freeze
    Reasoning::EFFORTS = %i[minimal low medium high xhigh max].freeze
    Reasoning::DISPLAYS = %i[summarized omitted].freeze
    # The thinking budget each effort maps to (Rust's table, extended).
    Reasoning::BUDGETS = { minimal: 1024, low: 2048, medium: 8192, high: 24_576, xhigh: 32_768,
                           max: 65_536 }.freeze
    # How {Reasoning.recognize} reads each kind of value.
    Reasoning::COERCERS = { Integer => :budget, Symbol => :from_name, String => :from_name, TrueClass => :from_name,
                            FalseClass => :from_name, Hash => :from_hash }.freeze
  end
end

require 'cosmos/llm/reasoning_options'
