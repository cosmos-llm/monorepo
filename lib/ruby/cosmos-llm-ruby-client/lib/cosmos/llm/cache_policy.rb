# frozen_string_literal: true

require 'cosmos/llm/block'
require 'cosmos/llm/message'

module Cosmos
  module Llm
    # A chat's prompt-caching policy ({Chat#with_caching}): where cache
    # breakpoints go on each request, and an optional cache key.
    #
    # - +ttl+: +'5m'+ (default) or +'1h'+, Anthropic's two lifetimes. It
    #   picks the hint ({Block::CACHE_HINTS}) every breakpoint gets.
    # - +key+: OpenAI's +prompt_cache_key+, which routes requests sharing a
    #   prefix to the same cache. Sent on chat-completions requests only.
    #
    # Placement is the Rust +apply_default_cache_breakpoints+
    # ({.apply_default_breakpoints}): the tool list, the last system
    # message, and the two newest chat messages. The last two move forward
    # each turn, so the prefix written by one request is read by the next.
    # Protocols without explicit breakpoints (OpenAI, Gemini) ignore the
    # hints and cache prefixes on their own.
    #
    # @example
    #   Cosmos::Llm::CachePolicy.new(ttl: '1h').hint # => :ephemeral_long
    CachePolicy = Data.define(:ttl, :key) do
      def initialize(ttl: nil, key: nil)
        ttl = ttl&.to_s
        unless ttl.nil? || CachePolicy::TTLS.key?(ttl)
          raise ArgumentError, "unknown cache ttl #{ttl.inspect} (expected #{CachePolicy::TTLS.keys.join(' or ')})"
        end

        super(ttl: ttl, key: key&.to_s)
      end

      # @param value [CachePolicy, Hash, Boolean, nil] +true+ is the default
      #   policy; +false+ and +nil+ are none
      # @return [CachePolicy, nil]
      def self.coerce(value)
        case value
        when nil, false then nil
        when true then new
        when CachePolicy then value
        when Hash then new(**value.transform_keys(&:to_sym).slice(:ttl, :key))
        else raise ArgumentError, "not a cache policy: #{value.inspect}"
        end
      end

      # @return [Symbol] the hint every breakpoint gets
      def hint = CachePolicy::TTLS.fetch(ttl || '5m')

      # @return [Hash] string keys, unset fields left out
      def to_h = { 'ttl' => ttl, 'key' => key }.compact

      # +request+ with this policy's breakpoints, and the cache key when the
      # protocol is chat completions and the request does not set one.
      #
      # @param request [CompletionRequest]
      # @param protocol [Class, nil] the {Protocol} it will be sent with
      # @return [CompletionRequest]
      def apply(request, protocol = nil)
        request = CachePolicy.apply_default_breakpoints(request, hint: hint)
        return request unless key && protocol&.name == 'Cosmos::Llm::Protocols::ChatCompletions'
        return request if request.extra.key?('prompt_cache_key')

        request.with(extra: request.extra.merge('prompt_cache_key' => key))
      end

      # Marks the breakpoints nearly every agent wants, as the Rust
      # +apply_default_cache_breakpoints+ does: the tool list
      # ({CompletionRequest#cache_tools}), the last system message, and the
      # two newest other messages. Earlier message hints are cleared first,
      # so it is safe to run on every turn. Block-level hints are left as
      # they are. Hash (legacy) messages are not touched.
      #
      # @param request [CompletionRequest]
      # @param hint [Symbol] +:ephemeral+ or +:ephemeral_long+
      # @return [CompletionRequest]
      def self.apply_default_breakpoints(request, hint: :ephemeral)
        messages = request.messages.map { |m| mark(m, nil) }
        marks = breakpoint_indices(messages)
        messages = messages.each_with_index.map { |m, i| marks.include?(i) ? mark(m, hint) : m }
        request.with(messages: messages, cache_tools: (hint if request.tools&.any?))
      end

      # @api private
      def self.mark(message, hint)
        message.is_a?(Message) && message.cache != hint ? message.with(cache: hint) : message
      end

      # @api private
      def self.breakpoint_indices(messages)
        ir = messages.each_index.select { |i| messages[i].is_a?(Message) }
        system, chat = ir.partition { |i| messages[i].role == :system }
        [system.last, *chat.last(2)].compact
      end
    end

    # Cache lifetimes and the hint each maps to.
    CachePolicy::TTLS = { '5m' => :ephemeral, '1h' => :ephemeral_long }.freeze
  end
end
