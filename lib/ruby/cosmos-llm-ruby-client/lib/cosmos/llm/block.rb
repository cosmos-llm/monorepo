# frozen_string_literal: true

require 'json'
require 'securerandom'

module Cosmos
  module Llm
    # Content blocks: the pieces a {Message} is made of.
    #
    # Each block is a +Data+ value with no behaviour beyond reading it.
    # {#to_h} gives a tagged, string-keyed hash (+{ 'type' => 'tool_use', ... }+)
    # whose shape matches the Rust client's serde output, so one set of golden
    # JSON fixtures serves both languages. {Block.from_h} reads it back.
    #
    # Fields the Rust IR does not have yet (+cache+ on a block, +origin+ on
    # thinking, +provider_id+ on a tool call, and the +document+ and +audio+
    # blocks) are written only when set. Rust ignores fields it does not know,
    # so a fixture that sets them still loads there.
    #
    # @example
    #   block = Cosmos::Llm::Block::Text.new(text: 'hi')
    #   block.to_h                                   # => { 'type' => 'text', 'text' => 'hi' }
    #   Cosmos::Llm::Block.from_h(block.to_h) == block # => true
    module Block
      # Prompt-cache hints. Only Anthropic acts on them.
      CACHE_HINTS = %i[ephemeral ephemeral_long].freeze

      # Normalizes a cache hint to a symbol, or nil.
      #
      # @param hint [Symbol, String, nil]
      # @return [Symbol, nil]
      # @raise [ArgumentError] for an unknown hint
      def self.cache_hint(hint)
        return nil if hint.nil?

        sym = hint.to_sym
        raise ArgumentError, "unknown cache hint #{hint.inspect}" unless CACHE_HINTS.include?(sym)

        sym
      end

      # Reads a key from a hash with either string or symbol keys.
      #
      # @api private
      def self.fetch(hash, key)
        hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym]
      end

      # Builds a hash from pairs, leaving out nil values.
      #
      # @api private
      def self.compact(pairs)
        pairs.compact
      end

      # +value+ with every hash's keys in sorted order, all the way down:
      # tool-call arguments serialized from it are the same bytes however
      # the hash was built, which keeps a cached prompt prefix stable.
      #
      # @param value [Object]
      # @return [Object]
      def self.canonical(value)
        case value
        when Hash then value.sort_by { |k, _| k.to_s }.to_h { |k, v| [k, canonical(v)] }
        when Array then value.map { |v| canonical(v) }
        else value
        end
      end

      # Parses a JSON-string tool argument list, as OpenAI sends it.
      # Malformed, empty or non-object arguments become an empty hash.
      #
      # @param args [String, Hash, nil]
      # @return [Hash]
      def self.parse_arguments(args)
        return args || {} unless args.is_a?(String)
        return {} if args.strip.empty?

        parsed = JSON.parse(args)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        {}
      end

      # Where the bytes of an image, document or audio clip are.
      #
      # +kind+ is +:base64+ (+media_type+ and +data+), +:url+ (+url+), or
      # +:file_id+ (+file_id+, a provider-side upload). Serialized with a
      # +type+ tag, as Rust's +ImageSource+ is.
      Source = Data.define(:kind, :media_type, :data, :url, :file_id) do
        def initialize(kind:, media_type: nil, data: nil, url: nil, file_id: nil)
          kind = kind.to_sym
          raise ArgumentError, "unknown source kind #{kind.inspect}" unless %i[base64 url file_id].include?(kind)

          super
        end

        # @return [Source] inline bytes, already base64 encoded
        def self.base64(media_type, data) = new(kind: :base64, media_type: media_type, data: data)

        # @return [Source] a URL the provider fetches itself
        def self.url(url) = new(kind: :url, url: url)

        # @return [Source] a file already uploaded to the provider
        def self.file_id(id) = new(kind: :file_id, file_id: id)

        # @return [Hash] the tagged JSON shape
        def to_h
          Block.compact('type' => kind.to_s, 'media_type' => media_type, 'data' => data,
                        'url' => url, 'file_id' => file_id)
        end

        # @param hash [Hash] a hash in the {#to_h} shape (+kind+ also accepted for +type+)
        # @return [Source]
        def self.from_h(hash)
          kind = Block.fetch(hash, :type) || Block.fetch(hash, :kind)
          new(kind: kind, media_type: Block.fetch(hash, :media_type), data: Block.fetch(hash, :data),
              url: Block.fetch(hash, :url), file_id: Block.fetch(hash, :file_id))
        end
      end

      # The provider and model that produced a block. Signed thinking is
      # replayed only to the model that wrote it; see {Protocol.replayable?}.
      Origin = Data.define(:provider, :model) do
        def initialize(provider:, model: nil)
          super(provider: provider&.to_s, model: model&.to_s)
        end

        # @return [Origin, nil] an Origin from an Origin, a hash, or nil
        def self.coerce(value)
          case value
          when nil, Origin then value
          when Hash then new(provider: Block.fetch(value, :provider), model: Block.fetch(value, :model))
          else raise ArgumentError, "origin must be a Hash or Origin, got #{value.class}"
          end
        end

        # @return [Hash]
        def to_h = Block.compact('provider' => provider, 'model' => model)
      end

      # Plain text.
      Text = Data.define(:text, :cache) do
        def initialize(text:, cache: nil)
          super(text: text.to_s, cache: Block.cache_hint(cache))
        end

        # @return [Hash]
        def to_h = Block.compact('type' => 'text', 'text' => text, 'cache' => cache&.to_s)
      end

      # An image.
      Image = Data.define(:source, :cache) do
        def initialize(source:, cache: nil)
          super(source: source.is_a?(Hash) ? Source.from_h(source) : source, cache: Block.cache_hint(cache))
        end

        # @return [Image] an inline image from raw bytes, base64 encoded here
        def self.base64(media_type, bytes) = new(source: Source.base64(media_type, [bytes].pack('m0')))

        # @return [Image] an image the provider fetches from +url+
        def self.url(url) = new(source: Source.url(url))

        # @return [Hash]
        def to_h = Block.compact('type' => 'image', 'source' => source.to_h, 'cache' => cache&.to_s)
      end

      # A document such as a PDF. +filename+ is optional; OpenAI wants one
      # for inline file data, and text converters name the file with it.
      Document = Data.define(:source, :mime_type, :cache, :filename) do
        def initialize(source:, mime_type: nil, cache: nil, filename: nil)
          super(source: source.is_a?(Hash) ? Source.from_h(source) : source,
                mime_type: mime_type, cache: Block.cache_hint(cache), filename: filename)
        end

        # @return [String, nil] +mime_type+, or the source's +media_type+
        def media_type = mime_type || source.media_type

        # @return [Hash]
        def to_h
          Block.compact('type' => 'document', 'source' => source.to_h, 'mime_type' => mime_type,
                        'filename' => filename, 'cache' => cache&.to_s)
        end
      end

      # An audio clip.
      Audio = Data.define(:source, :mime_type) do
        def initialize(source:, mime_type: nil)
          super(source: source.is_a?(Hash) ? Source.from_h(source) : source, mime_type: mime_type)
        end

        # @return [String, nil] +mime_type+, or the source's +media_type+
        def media_type = mime_type || source.media_type

        # @return [Hash]
        def to_h = Block.compact('type' => 'audio', 'source' => source.to_h, 'mime_type' => mime_type)
      end

      # Model reasoning. +signature+ makes it replayable to Anthropic (and
      # carries Gemini's +thoughtSignature+); +origin+ names the model that
      # wrote it. A block may have a signature and no text: Anthropic with
      # +display: :omitted+, or a Gemini signature on a non-thought part.
      #
      # {#inspect} shows the signature's length, not the signature.
      Thinking = Data.define(:text, :signature, :origin) do
        def initialize(text:, signature: nil, origin: nil)
          super(text: text.to_s, signature: signature, origin: Origin.coerce(origin))
        end

        # @return [Hash]
        def to_h
          Block.compact('type' => 'thinking', 'text' => text, 'signature' => signature,
                        'origin' => origin&.to_h)
        end

        # @return [String] the block with its signature redacted
        def inspect
          sig = signature && "[#{signature.to_s.length} chars redacted]"
          "#<data #{self.class.name} text=#{text.inspect}, signature=#{sig || 'nil'}, origin=#{origin.inspect}>"
        end
        alias_method :to_s, :inspect
      end

      # Anthropic's +redacted_thinking+: opaque, replayed verbatim.
      # {#inspect} shows the payload's length, not the payload.
      RedactedThinking = Data.define(:data, :origin) do
        def initialize(data:, origin: nil)
          super(data: data, origin: Origin.coerce(origin))
        end

        # @return [Hash]
        def to_h = Block.compact('type' => 'redacted_thinking', 'data' => data, 'origin' => origin&.to_h)

        # @return [String] the block with its payload redacted
        def inspect
          "#<data #{self.class.name} data=[#{data.to_s.length} chars redacted], origin=#{origin.inspect}>"
        end
        alias_method :to_s, :inspect
      end

      # A tool call requested by the model.
      #
      # +id+ is ours: it is what results refer to and what goes on the wire,
      # so it survives reloads and model switches. +provider_id+ keeps the
      # id the provider assigned, for logs and correlation.
      ToolUse = Data.define(:id, :name, :input, :provider_id) do
        def initialize(name:, id: nil, input: {}, provider_id: nil)
          super(id: id || ToolUse.new_id, name: name.to_s, input: input || {}, provider_id: provider_id)
        end

        # @return [String] a fresh id, short enough for every provider
        #   (OpenAI caps ids at 40 characters) and in Anthropic's alphabet
        def self.new_id = "call_#{SecureRandom.hex(12)}"

        # @return [Hash]
        def to_h
          Block.compact('type' => 'tool_use', 'id' => id, 'name' => name, 'input' => input,
                        'provider_id' => provider_id)
        end
      end

      # The result of a tool call. +content+ is an array of blocks, so text
      # and images can travel together.
      ToolResult = Data.define(:tool_use_id, :content, :is_error) do
        def initialize(tool_use_id:, content: [], is_error: false)
          super(tool_use_id: tool_use_id, content: Block.coerce_list(content), is_error: is_error ? true : false)
        end

        # @return [String] the text blocks of the result, joined
        def text = content.grep(Text).map(&:text).join

        # @return [Hash]
        def to_h
          hash = { 'type' => 'tool_result', 'tool_use_id' => tool_use_id, 'content' => content.map(&:to_h) }
          hash['is_error'] = true if is_error
          hash
        end
      end

      # Block classes by their +type+ tag.
      TYPES = {
        'text' => Text, 'image' => Image, 'document' => Document, 'audio' => Audio,
        'thinking' => Thinking, 'redacted_thinking' => RedactedThinking,
        'tool_use' => ToolUse, 'tool_result' => ToolResult
      }.freeze

      # Reads a block from its tagged hash.
      #
      # Also reads the Anthropic wire spellings that differ from the IR:
      # +thinking+ as the text key of a thinking block, and a string
      # +content+ on a tool result.
      #
      # @param hash [Hash] string or symbol keys
      # @return [Text, Image, Document, Audio, Thinking, RedactedThinking, ToolUse, ToolResult]
      # @raise [ArgumentError] for an unknown +type+
      def self.from_h(hash)
        type = fetch(hash, :type).to_s
        klass = TYPES.fetch(type) { raise ArgumentError, "unknown content block type #{type.inspect}" }
        klass.new(**attributes(type, hash))
      end

      # @api private
      def self.attributes(type, hash)
        get = ->(key) { fetch(hash, key) }
        case type
        when 'text' then { text: get[:text], cache: get[:cache] }
        when 'image' then { source: get[:source], cache: get[:cache] }
        when 'document'
          { source: get[:source], mime_type: get[:mime_type], cache: get[:cache], filename: get[:filename] }
        when 'audio' then { source: get[:source], mime_type: get[:mime_type] }
        when 'thinking'
          { text: get[:text] || get[:thinking], signature: get[:signature], origin: get[:origin] }
        when 'redacted_thinking' then { data: get[:data], origin: get[:origin] }
        when 'tool_use' then { id: get[:id], name: get[:name], input: get[:input], provider_id: get[:provider_id] }
        when 'tool_result'
          { tool_use_id: get[:tool_use_id], content: get[:content], is_error: get[:is_error] }
        end
      end
      private_class_method :attributes

      # Whether +value+ is one of the block classes.
      #
      # @return [Boolean]
      def self.block?(value)
        TYPES.value?(value.class)
      end

      # Coerces content to a frozen array of blocks.
      #
      # Accepts nil (no blocks), a string (one text block; an empty string is
      # no blocks), a block, a hash, or an array of any of those.
      #
      # @return [Array<Object>] frozen
      def self.coerce_list(content)
        list =
          case content
          when nil then []
          when String then content.empty? ? [] : [Text.new(text: content)]
          when Array then content.map { |item| coerce(item) }
          else [coerce(content)]
          end
        list.freeze
      end

      # Coerces one value to a block.
      #
      # @return [Object] a block
      def self.coerce(value)
        case value
        when String then Text.new(text: value)
        when Hash then from_h(value)
        else
          raise ArgumentError, "not a content block: #{value.inspect}" unless block?(value)

          value
        end
      end
    end
  end
end
