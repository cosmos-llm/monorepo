# frozen_string_literal: true

require 'json'
require 'cosmos/llm/usage'
require 'cosmos/llm/integrity'

module Cosmos
  module Llm
    # A fragment of reasoning in a {StreamChunk}. +index+ is the thinking
    # block's number as the provider gives it; {StreamAccumulator} joins the
    # fragments of one index into a {Block::Thinking} (or
    # {Block::RedactedThinking}).
    #
    # Mirrors the Rust +ThinkingDelta+, a tagged enum:
    # +{"type": "text", "index": 0, "text": "..."}+, +"signature"+ and
    # +"redacted"+ (with +data+).
    module ThinkingDelta
      # More reasoning text.
      Text = Data.define(:index, :text) do
        def to_h = { 'type' => 'text', 'index' => index, 'text' => text }
      end

      # The block's signature, sent once near the end of the block.
      Signature = Data.define(:index, :signature) do
        def to_h = { 'type' => 'signature', 'index' => index, 'signature' => signature }
      end

      # An opaque, redacted block.
      Redacted = Data.define(:index, :data) do
        def to_h = { 'type' => 'redacted', 'index' => index, 'data' => data }
      end

      # @param hash [Hash, nil] the tagged shape, string or symbol keys
      # @return [Text, Signature, Redacted, nil]
      def self.from_h(hash)
        return hash unless hash.is_a?(Hash)

        hash = hash.transform_keys(&:to_s)
        klass = TYPES[hash['type'].to_s]
        raise ArgumentError, "unknown thinking delta type #{hash['type'].inspect}" unless klass

        klass.new(**klass.members.to_h { |m| [m, hash[m.to_s]] })
      end

      # Delta classes by their +type+ tag.
      TYPES = { 'text' => Text, 'signature' => Signature, 'redacted' => Redacted }.freeze
    end

    # A partial tool call in a {StreamChunk}. Providers stream arguments as
    # JSON text, so +arguments+ is an unparsed fragment. Fragments of one
    # call share an +index+ (its position among the message's tool calls);
    # +id+ and +name+ come once, on the first fragment.
    #
    # Mirrors the Rust +ToolCallDelta+.
    ToolCallDelta = Data.define(:index, :id, :name, :arguments) do
      def initialize(index:, id: nil, name: nil, arguments: nil)
        super
      end

      # @param hash [Hash] string or symbol keys
      # @return [ToolCallDelta]
      def self.from_h(hash)
        new(**members.to_h { |m| [m, hash[m.to_s] || hash[m]] })
      end

      # @return [Hash] the Rust serde shape, unset fields left out
      def to_h = super.transform_keys(&:to_s).compact
    end

    # One step of a streamed response, the same shape for every protocol.
    #
    # - +delta+: text to append (empty when the chunk carries none);
    # - +finish_reason+: set when the model stopped, as the provider names it
    #   (+"stop"+, +"tool_calls"+, +"end_turn"+, +"STOP"+, ...);
    # - +tool_calls+: {ToolCallDelta}s this chunk advances;
    # - +usage+: a {Usage}, usually on the last chunk only;
    # - +thinking+: a {ThinkingDelta};
    # - +warning+: an {Integrity::StreamWarning} a stream filter set when it
    #   removed something from the text (a fabricated +## user+ line);
    # - +markers+: {Integrity::Marker}s a filter stripped from the text.
    #
    # Mirrors the Rust +StreamChunk+; {#to_h} and {.from_h} use its JSON
    # (+lib/rust/cosmos-llm-rust/tests/golden/stream_chunk_thinking.json+).
    # {#to_s} is the text, so +print chunk+ prints what streamed.
    #
    # @example
    #   message = client.stream(messages: [Cosmos::Llm::Message.user('Hi')]) { |chunk| print chunk.text }
    StreamChunk = Data.define(:delta, :finish_reason, :tool_calls, :usage, :thinking, :warning, :markers) do
      def initialize(delta: '', finish_reason: nil, tool_calls: [], usage: nil, thinking: nil, warning: nil, # rubocop:disable Metrics/ParameterLists
                     markers: [])
        super(delta: delta.to_s.dup.freeze, finish_reason: finish_reason,
              tool_calls: Array(tool_calls).map { |t| t.is_a?(Hash) ? ToolCallDelta.from_h(t) : t }.freeze,
              usage: Usage.coerce(usage), thinking: ThinkingDelta.from_h(thinking),
              warning: Integrity::StreamWarning.from_h(warning),
              markers: Array(markers).map { |m| Integrity::Marker.from_h(m) }.freeze)
      end

      # @return [StreamChunk] a chunk carrying only text
      def self.text(delta) = new(delta: delta)

      # @param hash [Hash] the Rust serde shape, string or symbol keys
      # @return [StreamChunk]
      def self.from_h(hash)
        new(**members.to_h { |m| [m, hash[m.to_s] || hash[m]] }.compact)
      end

      # @return [String] the text fragment ({#delta})
      def text = delta

      # @return [String] the text fragment
      def to_s = delta

      # Whether the chunk carries nothing: bookkeeping events (Anthropic's
      # +ping+, an OpenAI role preamble) parse to empty chunks, which
      # {Provider#stream} does not yield.
      #
      # @return [Boolean]
      def empty?
        delta.empty? && finish_reason.nil? && tool_calls.empty? && usage.nil? && thinking.nil? && warning.nil? &&
          markers.empty?
      end

      # @return [Hash] the Rust serde shape: empty text and tool calls, and
      #   nil fields, left out
      def to_h
        optional = { 'usage' => usage, 'thinking' => thinking, 'warning' => warning }.transform_values { |v| v&.to_h }
        { 'delta' => delta, 'finish_reason' => finish_reason, 'tool_calls' => tool_calls.map(&:to_h), **optional,
          'markers' => markers.map(&:to_h) }.reject { |_, value| [nil, '', []].include?(value) }
      end

      def to_json(*args) = to_h.to_json(*args)
    end
  end
end
