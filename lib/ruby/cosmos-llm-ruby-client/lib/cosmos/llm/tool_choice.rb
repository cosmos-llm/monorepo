# frozen_string_literal: true

require 'json'
require 'cosmos/llm/tool_schema'

module Cosmos
  module Llm
    # How the model may use the tools it is offered, in a form every
    # protocol lowers to its own field.
    #
    # - +mode+: +:auto+ (the model decides), +:none+ (no tool calls),
    #   +:required+ (at least one call) or +:tool+ (a call to +name+);
    # - +name+: the tool a +:tool+ choice forces;
    # - +parallel+: +false+ asks for at most one call per reply
    #   (+calls: :one+); nil leaves it to the provider.
    #
    # | mode        | chat completions   | Anthropic          | Gemini (+functionCallingConfig+) | Cohere v2    |
    # |-------------|--------------------|--------------------|----------------------------------|--------------|
    # | +:auto+     | +"auto"+           | +{type: "auto"}+   | +AUTO+                           | (left out)   |
    # | +:none+     | +"none"+           | +{type: "none"}+   | +NONE+                           | +"NONE"+     |
    # | +:required+ | +"required"+       | +{type: "any"}+    | +ANY+                            | +"REQUIRED"+ |
    # | +:tool+     | +{type: function}+ | +{type: "tool"}+   | +ANY+, +allowedFunctionNames+    | raises       |
    #
    # +parallel: false+ becomes +parallel_tool_calls: false+ (chat
    # completions) or +disable_parallel_tool_use: true+ (Anthropic);
    # Gemini and Cohere have no such field, and the chat's call cap
    # ({Chat#with_tool_options} +calls:+) enforces it on our side.
    #
    # A choice is only sent with tools: without any, +:auto+ and +:none+
    # are left out and a forced choice raises {InvalidToolChoiceError}, as
    # does a +:tool+ choice naming a tool the request does not offer.
    #
    # {CompletionRequest#tool_choice} may also hold a provider-shaped value.
    # {.recognize} reads the common ones (+"auto"+, +"none"+, +"required"+,
    # +"any"+, OpenAI's +{type: "function", function: {name:}}+, Anthropic's
    # +{type: "tool", name:}+, ...), so they are lowered for whichever
    # provider the request goes to; anything else is sent as it is.
    #
    # @example
    #   Cosmos::Llm::ToolChoice.coerce(:required).to_h # => { 'mode' => 'required' }
    #   Cosmos::Llm::ToolChoice.coerce('search').name  # => "search"
    ToolChoice = Data.define(:mode, :name, :parallel) do
      def initialize(mode:, name: nil, parallel: nil)
        mode = mode.to_sym
        raise ArgumentError, "unknown tool choice mode #{mode.inspect}" unless ToolChoice::MODES.include?(mode)
        raise ArgumentError, 'a :tool choice needs the tool name' if mode == :tool && name.to_s.empty?

        parallel = parallel ? true : false unless parallel.nil?
        super(mode: mode, name: mode == :tool ? name.to_s : nil, parallel: parallel)
      end

      # A choice from what a caller writes: a mode (+:auto+, +:none+,
      # +:required+; +:any+ is +:required+), a tool name, a tool (anything
      # with +to_anthropic_schema+, such as a +Tool::Definition+ or a tool
      # class), a hash {.recognize} reads, or a {ToolChoice}.
      #
      # @param value [ToolChoice, Symbol, String, Hash, #to_anthropic_schema, nil]
      # @param parallel [Boolean, nil]
      # @return [ToolChoice, nil] nil for nil
      # @raise [ArgumentError] for a hash it cannot read
      def self.coerce(value, parallel: nil)
        return nil if value.nil?

        choice = recognize(value) || named(value) ||
                 raise(ArgumentError, "not a tool choice: #{value.inspect}")
        parallel.nil? ? choice : choice.with(parallel: parallel)
      end

      # A choice from a provider-shaped value, or nil when the value is not
      # one this reads (it is then sent as it is).
      #
      # @param value [Object]
      # @return [ToolChoice, nil]
      def self.recognize(value)
        case value
        when ToolChoice then value
        when Symbol, String then keyword(value)
        when Hash then from_wire(JSON.parse(JSON.generate(value)))
        end
      end

      # @param hash [Hash] the {#to_h} shape
      # @return [ToolChoice]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(mode: hash.fetch('mode'), name: hash['name'], parallel: hash['parallel'])
      end

      # @api private
      def self.keyword(value)
        mode = ToolChoice::KEYWORDS[value.to_s.downcase]
        mode && new(mode: mode)
      end

      # @api private
      def self.named(value)
        return new(mode: :tool, name: value.to_s) if value.is_a?(Symbol) || value.is_a?(String)
        return new(mode: :tool, name: ToolSchema.normalize(value)['name']) if value.respond_to?(:to_anthropic_schema)

        nil
      end

      # Reads {#to_h}, OpenAI's and Anthropic's shapes.
      #
      # @api private
      def self.from_wire(hash)
        return from_h(hash) if hash.key?('mode')

        type = hash['type']
        return function(hash) if type == 'function'
        return hash['name'] && anthropic(:tool, hash) if type == 'tool'

        %w[auto any none].include?(type) ? anthropic(ToolChoice::KEYWORDS.fetch(type), hash) : nil
      end

      # @api private
      def self.function(hash)
        name = hash.dig('function', 'name') || hash['name']
        name && new(mode: :tool, name: name)
      end

      # @api private
      def self.anthropic(mode, hash)
        disabled = hash['disable_parallel_tool_use']
        new(mode: mode, name: hash['name'], parallel: disabled.nil? ? nil : !disabled)
      end

      private_class_method :keyword, :named, :from_wire, :function, :anthropic

      # Whether the model must call a tool.
      #
      # @return [Boolean]
      def forced? = %i[required tool].include?(mode)

      # The choice for a request after the model has used its tools: a
      # forced choice becomes +:auto+ (otherwise the model could never
      # answer in text), keeping {#parallel}.
      #
      # @return [ToolChoice]
      def relaxed = forced? ? with(mode: :auto, name: nil) : self

      # Checks the choice against the tools a request offers.
      #
      # @param tool_names [Array<String>]
      # @param provider [String, nil] for the message
      # @return [void]
      # @raise [InvalidToolChoiceError]
      def check!(tool_names, provider: nil)
        if forced? && tool_names.empty?
          raise InvalidToolChoiceError.new("tool choice #{label} needs a tool, and none is offered", provider: provider)
        end
        return unless mode == :tool && !tool_names.include?(name)

        raise InvalidToolChoiceError.new("tool choice #{name.inspect} names no offered tool " \
                                         "(offered: #{tool_names.join(', ')})", provider: provider)
      end

      # @return [String] +"auto"+, +"required"+, +"tool search"+, ...
      def label = mode == :tool ? "tool #{name}" : mode.to_s

      # @return [Hash] string keys; +name+ and +parallel+ only when set
      def to_h = { 'mode' => mode.to_s, 'name' => name, 'parallel' => parallel }.compact

      # @return [String]
      def to_json(*args) = to_h.to_json(*args)

      # The names of the tools in a request's +tools+, in any shape
      # {ToolSchema.normalize} reads.
      #
      # @param tools [Array, nil]
      # @return [Array<String>]
      def self.tool_names(tools)
        Array(tools).filter_map do |tool|
          ToolSchema.normalize(tool)['name']
        rescue ArgumentError
          nil
        end
      end
    end

    # What {ToolChoice#mode} can be.
    ToolChoice::MODES = %i[auto none required tool].freeze
    # Words {ToolChoice.recognize} reads as a mode.
    ToolChoice::KEYWORDS = { 'auto' => :auto, 'none' => :none, 'required' => :required, 'any' => :required }.freeze

    # How a {Protocol} lowers a {ToolChoice}: the checks every protocol
    # shares. Each protocol writes the choice into its own field.
    #
    # @api private
    module ToolChoiceLowering
      # Whether this protocol writes a {ToolChoice} into its own field. One
      # that does not sends +tool_choice+ as it is, so the generic option
      # checks apply to it.
      #
      # @return [Boolean]
      def lowers_tool_choice? = false

      # The request's choice when it is one this protocol lowers, checked
      # against the request's tools; nil when there is none, when it is
      # provider-shaped and unread, or when the request offers no tools and
      # the choice does not force a call (it is then left out).
      #
      # @param request [CompletionRequest]
      # @param provider [String, nil]
      # @return [ToolChoice, nil]
      # @raise [InvalidToolChoiceError]
      def portable_tool_choice(request, provider: nil)
        return nil unless lowers_tool_choice?

        choice = ToolChoice.recognize(request.tool_choice)
        return nil unless choice

        names = ToolChoice.tool_names(request.tools)
        choice.check!(names, provider: provider)
        names.empty? ? nil : choice
      end

      # Takes the request's +tool_choice+ out of +body+ when it is one this
      # protocol lowers, for the protocol to write in its own shape. A
      # provider-shaped value it does not read stays in +body+.
      #
      # @param body [Hash] string keys
      # @param request [CompletionRequest]
      # @return [ToolChoice, nil] the choice to write, nil when there is
      #   nothing to write
      def take_tool_choice(body, request)
        return nil unless lowers_tool_choice? && ToolChoice.recognize(request.tool_choice)

        body.delete('tool_choice')
        portable_tool_choice(request)
      end

      # Whether +choice+ is one this protocol cannot express (raises
      # {UnsupportedParameterError} for +tool_choice+).
      #
      # @param _choice [ToolChoice]
      # @return [Boolean]
      def rejects_tool_choice?(_choice) = false

      # The option {Protocol#check_options!} reports for the request's tool
      # choice, if any: +"tool_choice"+ when this protocol cannot express
      # it. Raises for a choice the request's tools cannot satisfy.
      #
      # @param request [CompletionRequest]
      # @param provider [String, nil]
      # @return [String, nil]
      # @raise [InvalidToolChoiceError]
      def unsendable_tool_choice(request, provider: nil)
        choice = portable_tool_choice(request, provider: provider)
        choice && rejects_tool_choice?(choice) ? 'tool_choice' : nil
      end

      # The option keys {Protocol#check_options!} looks at: the request's,
      # without +tool_choice+ when this protocol lowers it.
      #
      # @api private
      def checked_option_keys(request)
        keys = request.to_options.keys
        lowers_tool_choice? && ToolChoice.recognize(request.tool_choice) ? keys - ['tool_choice'] : keys
      end
    end
  end
end
