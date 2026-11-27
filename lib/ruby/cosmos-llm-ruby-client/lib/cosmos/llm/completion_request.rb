# frozen_string_literal: true

require 'json'
require 'cosmos/llm/message'
require 'cosmos/llm/response_schema'

module Cosmos
  module Llm
    # A chat request, before any provider has seen it: the input IR of every
    # {Protocol}.
    #
    # It mirrors the Rust client's +CompletionRequest+ field for field, so
    # {#to_h} and {.from_h} read and write the same JSON (see
    # +lib/rust/cosmos-llm-rust/tests/golden/completion_request.json+).
    #
    # - +messages+: {Message} values, or legacy provider-shaped hashes. A
    #   protocol lowers {Message} values and passes hashes through unchanged.
    # - +extra+: top-level fields written into the request body as they are
    #   (OpenRouter's +provider+ block, +response_format+, ...). A key that
    #   collides with a field the protocol builds wins.
    # - Structured output is +extra['response_format']+, in the OpenAI shape,
    #   as the Rust client carries it: {#with_schema} sets it, {#schema} reads
    #   it, and every protocol lowers it to its own field or raises
    #   {UnsupportedParameterError} ({Protocol#check_options!}).
    # - +reasoning+ and +cache_tools+ are carried, but no protocol lowers them
    #   yet (-1060, -1061); a protocol raises {UnsupportedParameterError}
    #   rather than drop them.
    #
    # @example
    #   req = Cosmos::Llm::CompletionRequest.new(model: 'gpt-4o', messages: [Cosmos::Llm::Message.user('hi')])
    #   req.to_h # => { 'model' => 'gpt-4o', 'messages' => [{ 'role' => 'user', 'content' => [...] }] }
    CompletionRequest = Data.define(:model, :messages, :temperature, :max_tokens, :top_p, :stop, :tools,
                                    :tool_choice, :extra, :reasoning, :cache_tools) do
      def initialize(model: nil, messages: [], temperature: nil, max_tokens: nil, top_p: nil, stop: nil, tools: nil,
                     tool_choice: nil, extra: {}, reasoning: nil, cache_tools: nil)
        super(model: model, messages: Array(messages).dup.freeze, temperature: temperature, max_tokens: max_tokens,
              top_p: top_p, stop: stop, tools: tools, tool_choice: tool_choice,
              extra: (extra || {}).transform_keys(&:to_s).freeze, reasoning: reasoning,
              cache_tools: cache_tools && Block.cache_hint(cache_tools))
      end

      # @api private
      def self.fields = members - %i[extra]

      # Lowers a legacy +completion(**options)+ hash. Keys may be strings or
      # symbols. The fields above are read from it; every other key goes to
      # +extra+ and so reaches the wire unchanged, as it always has.
      #
      # +reasoning+ and +cache_tools+ stay in +extra+ here, because callers
      # who pass them in a hash mean the provider's own field of that name
      # (OpenRouter's +reasoning+), not the IR's.
      #
      # @param options [Hash, CompletionRequest]
      # @return [CompletionRequest]
      def self.from_options(options)
        return options if options.is_a?(CompletionRequest)

        options = (options || {}).to_h
        known = CompletionRequest::OPTION_FIELDS.to_h { |f| [f, Block.fetch(options, f)] }
        extra = options.reject { |k, _| CompletionRequest::OPTION_FIELDS.include?(k.to_sym) }
        new(**known, messages: known[:messages] || [], extra: extra)
      end

      # Reads the Rust serde shape. Messages go through {Message.from_h}.
      #
      # @param hash [Hash] string or symbol keys
      # @return [CompletionRequest]
      def self.from_h(hash)
        args = fields.to_h { |f| [f, Block.fetch(hash, f)] }
        args[:messages] = Array(args[:messages]).map { |m| Message.coerce(m) }
        new(**args, extra: Block.fetch(hash, :extra) || {})
      end

      # The Rust serde shape, string keys, unset fields left out. Legacy hash
      # messages are written as they are.
      #
      # @return [Hash]
      def to_h
        hash = { 'model' => model, 'messages' => messages.map { |m| m.is_a?(Message) ? m.to_h : m } }
        %i[temperature max_tokens top_p stop tools tool_choice].each { |f| hash[f.to_s] = public_send(f) }
        hash['extra'] = extra unless extra.empty?
        hash['reasoning'] = reasoning
        hash['cache_tools'] = cache_tools&.to_s
        JSON.parse(JSON.generate(hash.compact))
      end

      # @return [String] {#to_h} as JSON
      def to_json(*args) = to_h.to_json(*args)

      # The +response_format+ the request asks for, string keys, if any.
      #
      # @return [Hash, nil]
      def response_format
        format = extra['response_format']
        format.is_a?(Hash) ? ResponseSchema.json(format) : format
      end

      # @return [ResponseSchema, nil] the schema the output must match, read
      #   from {#response_format}
      def schema = ResponseSchema.from_response_format(response_format)

      # A copy that asks for output matching +schema+, or with no
      # +response_format+ when +schema+ is nil.
      #
      # @param schema [Object] anything {ResponseSchema.coerce} takes
      # @return [CompletionRequest]
      def with_schema(schema, **options)
        rs = ResponseSchema.coerce(schema, **options)
        rest = extra.except('response_format')
        with(extra: rs ? rest.merge('response_format' => rs.to_response_format) : rest)
      end

      # @return [Boolean] whether +messages+ holds any {Message} values
      def ir_messages? = messages.any?(Message)

      # The sampling fields every protocol understands, as a hash with the
      # wire names chat completions and Anthropic share, unset ones left out.
      #
      # @return [Hash]
      def sampling
        { 'temperature' => temperature, 'max_tokens' => max_tokens, 'top_p' => top_p, 'stop' => stop }.compact
      end

      # The top-level fields a legacy options hash had, string keys: every IR
      # field that is set, then +extra+. +messages+ are left as they are, and
      # left out when there are none.
      #
      # @return [Hash]
      def to_options
        out = { 'model' => model, 'messages' => (messages unless messages.empty?) }
        %i[temperature max_tokens top_p stop tools tool_choice].each { |f| out[f.to_s] = public_send(f) }
        out.compact.merge(extra)
      end
    end

    # Fields {CompletionRequest.from_options} reads from an options hash.
    CompletionRequest::OPTION_FIELDS = %i[model messages temperature max_tokens top_p stop tools tool_choice].freeze
  end
end
