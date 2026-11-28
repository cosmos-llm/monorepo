# frozen_string_literal: true

require 'json'
require 'cosmos/llm/block'
require 'cosmos/llm/errors'
require 'cosmos/llm/usage'

module Cosmos
  module Llm
    # One message in a conversation: a role and an ordered list of content
    # blocks ({Block}).
    #
    # This is the provider-neutral IR. Providers lower messages to their wire
    # JSON ({Protocol}) and parse responses back into one (+response.to_message+).
    #
    # - +role+: +:system+, +:user+, +:assistant+ or +:tool+.
    # - +content+: frozen array of blocks.
    # - +name+: optional tool name some providers attach to a result.
    # - +cache+: a prompt-cache breakpoint after the last block
    #   (+:ephemeral+ or +:ephemeral_long+).
    # - +meta+: +finish_reason+, +usage+ (a {Usage}), +model+, +provider+
    #   and +raw+ (the parsed response body). Not part of the Rust shape;
    #   {#to_h} writes it only when set, and never writes +raw+.
    #
    # {#to_h} and {.from_h} use the Rust client's serde shape, so golden
    # fixtures are shared. {.from_h} also accepts the older hash shapes
    # callers pass today: a string +content+, +tool_call_id+ for a result, and
    # +tool_calls+ (flat or OpenAI function-call form) on an assistant turn.
    #
    # @example
    #   msg = Cosmos::Llm::Message.user('What is 2+2?')
    #   msg.to_h # => { 'role' => 'user', 'content' => [{ 'type' => 'text', 'text' => 'What is 2+2?' }] }
    Message = Data.define(:role, :content, :name, :cache, :meta) do
      def initialize(role:, content: [], name: nil, cache: nil, meta: {})
        role = role.to_sym
        raise ArgumentError, "unknown role #{role.inspect}" unless Message::ROLES.include?(role)

        super(role: role, content: Block.coerce_list(content), name: name,
              cache: Block.cache_hint(cache), meta: Message.meta(meta))
      end

      # @return [Message] a +system+ message
      def self.system(content) = new(role: :system, content: content)

      # @return [Message] a +user+ message from text or blocks
      def self.user(content) = new(role: :user, content: content)

      # @return [Message] an +assistant+ message from text or blocks
      def self.assistant(content) = new(role: :assistant, content: content)

      # A message carrying one tool result back to the model.
      #
      # @param tool_use_id [String] the +id+ of the {Block::ToolUse} this answers
      # @param content [String, Array] text or blocks
      # @param is_error [Boolean] whether the tool failed
      # @return [Message]
      def self.tool_result(tool_use_id, content, is_error: false, name: nil)
        new(role: :tool, name: name,
            content: [Block::ToolResult.new(tool_use_id: tool_use_id, content: content, is_error: is_error)])
      end

      # Coerces a message or a hash in any accepted shape.
      #
      # @param value [Message, Hash]
      # @return [Message]
      def self.coerce(value)
        case value
        when Message then value
        when Hash then from_h(value)
        else raise ArgumentError, "not a message: #{value.inspect}"
        end
      end

      # Reads a message from a hash: the Rust serde shape, or the older one.
      #
      # Unknown block types are skipped with a warning, so a fixture written
      # by a newer client still loads.
      #
      # @param hash [Hash] string or symbol keys
      # @return [Message]
      def self.from_h(hash)
        get = ->(key) { Block.fetch(hash, key) }
        content = legacy_content(get[:content])
        if (id = get[:tool_call_id])
          content = [Block::ToolResult.new(tool_use_id: id, content: content)]
        end
        content += Array(get[:tool_calls]).map { |call| legacy_tool_call(call) }
        new(role: get[:role], content: content, name: get[:name], cache: get[:cache], meta: get[:meta] || {})
      end

      # Symbol keys, and +usage+ as a {Usage} (a hash read back from JSON is
      # coerced).
      #
      # @api private
      def self.meta(meta)
        meta = (meta || {}).transform_keys(&:to_sym)
        meta[:usage] = Usage.coerce(meta[:usage]) if meta[:usage].is_a?(Hash)
        meta.freeze
      end

      # @api private
      def self.legacy_content(content)
        return Block.coerce_list(content) unless content.is_a?(Array)

        content.filter_map do |item|
          Block.coerce(item)
        rescue ArgumentError => e
          raise unless item.is_a?(Hash) && e.message.start_with?('unknown content block type')

          warn "cosmos-llm: skipping #{e.message}"
          nil
        end
      end
      private_class_method :legacy_content

      # A tool call in the flat (+id+, +name+, +input+) or OpenAI
      # (+function.name+, JSON-string +function.arguments+) form.
      #
      # @api private
      def self.legacy_tool_call(call)
        return call if call.is_a?(Block::ToolUse)

        function = Block.fetch(call, :function)
        if function
          args = Block.fetch(function, :arguments)
          input = args.is_a?(String) ? Block.parse_arguments(args) : args
          Block::ToolUse.new(id: Block.fetch(call, :id), name: Block.fetch(function, :name), input: input)
        else
          Block::ToolUse.new(id: Block.fetch(call, :id), name: Block.fetch(call, :name),
                             input: Block.fetch(call, :input))
        end
      end
      private_class_method :legacy_tool_call

      # @return [Boolean] whether the reply was cut short by a cancel
      #   ({ChatCancel}): +meta[:finish_reason]+ is +cancelled+
      def cancelled? = meta[:finish_reason].to_s == 'cancelled'

      # @return [String] the text blocks joined; for a tool result, the text inside it
      def text
        content.map do |block|
          case block
          when Block::Text then block.text
          when Block::ToolResult then block.text
          end
        end.join
      end

      # The reply's text parsed as JSON: what a request made with a schema
      # ({Chat#with_schema}) comes back as. Parsed on each call; nothing is
      # stored on the message.
      #
      # @return [Object] usually a Hash
      # @raise [ParseError] when the text is not JSON; +raw+ holds it
      def parsed
        raw = text
        JSON.parse(raw)
      rescue JSON::ParserError => e
        raise ParseError.new("reply is not valid JSON: #{e.message.lines.first&.strip}", raw: raw)
      end

      # @return [Array<Block::ToolUse>] the tool calls this message requested, in order
      def tool_calls = content.grep(Block::ToolUse)

      # @return [Array<Block::ToolResult>] the tool results this message carries
      def tool_results = content.grep(Block::ToolResult)

      # @return [String, nil] the thinking text joined, or nil when there is
      #   none (a signature-only block has no text)
      def thinking
        text = content.grep(Block::Thinking).map(&:text).join
        text.empty? ? nil : text
      end

      # @return [Array<Block::Thinking, Block::RedactedThinking>] the
      #   reasoning blocks, signatures included, in order
      def thinking_blocks = content.select { |b| b.is_a?(Block::Thinking) || b.is_a?(Block::RedactedThinking) }

      # @return [Boolean] whether this message requested tool calls
      def tool_call? = !tool_calls.empty?

      # @return [Boolean] whether this message carries a tool result
      def tool_result? = role == :tool || !tool_results.empty?

      # @return [String, nil] the id of the first call this message answers
      def tool_result_id = tool_results.first&.tool_use_id

      # The tagged JSON shape, string keys. +meta+ is written without +raw+,
      # and only when something is left.
      #
      # @return [Hash]
      def to_h
        hash = { 'role' => role.to_s, 'content' => content.map(&:to_h) }
        hash['name'] = name if name
        hash['cache'] = cache.to_s if cache
        persisted = meta.except(:raw)
        hash['meta'] = JSON.parse(JSON.generate(persisted)) unless persisted.empty?
        hash
      end

      # @return [String] {#to_h} as JSON
      def to_json(*args) = to_h.to_json(*args)
    end

    # Roles a {Message} can have.
    Message::ROLES = %i[system user assistant tool].freeze
  end
end
