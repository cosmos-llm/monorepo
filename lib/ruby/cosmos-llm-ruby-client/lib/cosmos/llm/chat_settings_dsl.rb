# frozen_string_literal: true

require 'json'
require 'cosmos/llm/chat_state'
require 'cosmos/llm/tool_schema'
require 'cosmos/llm/response_schema'

module Cosmos
  module Llm
    # The sticky +with_*+ setters of {Chat}. Each one changes the chat's
    # {ChatState} and returns the chat, so they chain. A setting holds for
    # every later request until it is set again.
    #
    # Expects the including class to keep its state in +@state+ and tool
    # handlers in +@handlers+.
    module ChatSettingsDsl
      # Sets the system prompt, replacing any earlier one.
      #
      # @param text [String, nil] nil removes it
      # @return [self]
      def with_instructions(text) = update_settings(instructions: text)

      # @return [self]
      def with_temperature(value) = update_settings(temperature: value)

      # @return [self]
      def with_max_tokens(value) = update_settings(max_tokens: value)

      # @return [self]
      def with_top_p(value) = update_settings(top_p: value)

      # @return [self]
      def with_stop(sequences) = update_settings(stop: sequences)

      # @param choice [ToolChoice, String, Hash] a {ToolChoice}, or a
      #   provider-shaped value: one {ToolChoice.recognize} reads is lowered
      #   for each provider, any other is sent as it is. See
      #   {ChatToolOptions#with_tool_options} (+choice:+) for the portable form.
      # @return [self]
      def with_tool_choice(choice) = update_settings(tool_choice: choice)

      # Asks for replies that match a JSON Schema, until changed. Each
      # protocol lowers it to its native structured output (OpenAI
      # +response_format+, Anthropic +output_config.format+, Gemini
      # +responseSchema+); one that has none raises
      # {UnsupportedParameterError} when the request is made. Read a reply
      # with {Message#parsed}.
      #
      # @param schema [Hash, #output_json_schema, #to_json_schema, ResponseSchema, nil]
      #   a JSON Schema, a +Cosmos::Llm::Signature+ (its output fields), or
      #   anything {ResponseSchema.coerce} takes; nil removes it
      # @param name [String, nil] the schema's name, where the API wants one
      # @param strict [Boolean, nil] OpenAI's +strict+ (default true)
      # @return [self]
      # @example
      #   chat.with_schema({ type: 'object', properties: { city: { type: 'string' } }, required: ['city'],
      #                      additionalProperties: false })
      #   chat.ask('Where is the Louvre?').parsed # => { "city" => "Paris" }
      def with_schema(schema, name: nil, strict: nil)
        update_settings(schema: ResponseSchema.coerce(schema, name: name, strict: strict))
      end

      # Asks the model to reason before it answers, until changed.
      #
      # - +with_thinking+: the model's registered default (the middle of its
      #   effort levels), resolved again when {Chat#with_model} switches;
      # - +with_thinking(false)+: no reasoning asked for; +nil+ removes the
      #   setting;
      # - +with_thinking(effort: :high)+, +(budget: 8000)+, +(:low)+,
      #   +(4096)+, and +display: :summarized | :omitted+.
      #
      # The setting is fitted to the model's registry entry when each
      # request is sent ({Reasoning#resolve}): an effort the model lacks
      # moves to the nearest, a budget is clamped, and a model known not to
      # reason raises {ConfigurationError}.
      #
      # @param setting [Object] see {Reasoning.coerce}
      # @param split_think_tags [Boolean, nil] also move +<think>+ spans in
      #   reply text to thinking (open models over chat completions)
      # @return [self]
      # @example
      #   chat.with_thinking(effort: :high, display: :summarized).ask('Why?').thinking
      def with_thinking(setting = :default, split_think_tags: nil, **options)
        fields = { thinking: Reasoning.coerce(options.empty? ? setting : options) }
        fields[:split_think_tags] = split_think_tags unless split_think_tags.nil?
        update_settings(**fields)
      end

      # Turns on prompt caching, until changed: every request marks the
      # tool list, the system prompt and the two newest messages as cache
      # breakpoints ({CachePolicy}). Anthropic sends them as
      # +cache_control+ (four at most); OpenAI and Gemini cache prefixes on
      # their own and ignore them. +with_caching(false)+ turns it off.
      #
      # @param enabled [Boolean]
      # @param ttl [String, nil] +'5m'+ (default) or +'1h'+
      # @param key [String, nil] OpenAI +prompt_cache_key+ (chat completions only)
      # @return [self]
      # @example
      #   chat.with_caching(ttl: '1h').ask('...')
      def with_caching(enabled = :on, ttl: nil, key: nil)
        update_settings(caching: enabled == false ? nil : CachePolicy.new(ttl: ttl, key: key))
      end

      # Provider fields sent verbatim, merged into earlier ones.
      #
      # @param params [Hash]
      # @return [self]
      # @example
      #   chat.with_params(response_format: { type: 'json_object' })
      def with_params(**params)
        update_settings(params: @state.settings.params.merge(JSON.parse(JSON.generate(params))))
      end

      # Offers tools to the model, after the ones already offered (a tool of
      # the same name is replaced).
      #
      # @param tools [Array<Hash, #to_anthropic_schema>] schema hashes in any
      #   {ToolSchema.normalize} form, or tool objects; an object that also
      #   responds to +call+ is run when the model calls it
      # @param replace [Boolean] drop the tools offered so far first
      # @return [self]
      def with_tools(*tools, replace: false)
        if replace
          @handlers = {}
          @state = @state.with(tools: [])
        end
        tools.flatten.each { |tool| add_tool(tool) }
        self
      end

      # @return [self]
      def with_tool(tool) = with_tools(tool)

      # Offers tools that are worked out again for every request, under
      # +key+: an MCP server whose tools come and go, say. Like
      # {Chat#with_extra_instructions} it is not data: it stays on the chat
      # object, out of {ChatState}, +to_h+ and {Chat#tools}.
      #
      # +source+ responds to +tools+ (or +call+) and returns tool objects,
      # as {#with_tools} takes them. It is read when a request is built, and
      # the calls the reply makes run on the tools that request offered, so
      # a tool that has gone since still answers its call (usually with an
      # error the model can read). A tool given to {#with_tools} wins over a
      # toolset tool of the same name.
      #
      # @param key [Symbol, String] replaces an earlier toolset under it
      # @param source [#tools, #call, nil] nil removes it
      # @return [self]
      # @example
      #   chat.with_toolset(:github, Cosmos::Llm::MCP.connect(command: %w[github-mcp-server stdio]))
      def with_toolset(key, source = nil, &block)
        source = block if block
        source.nil? ? @toolsets.delete(key.to_sym) : @toolsets[key.to_sym] = source
        @toolset_handlers = nil
        self
      end

      private

      # The toolset tools for the next request, as {ToolSchema} hashes.
      # Remembers their handlers for the calls the reply makes.
      def toolset_schemas
        offered = tools.map { |t| t['name'] }
        @toolset_handlers = {}
        @toolsets.values.flat_map { |source| toolset_tools(source) }.filter_map do |tool|
          schema = ToolSchema.normalize(tool)
          next if offered.include?(schema['name'])

          offered << schema['name']
          keep_toolset_handler(schema['name'], tool)
          schema
        end
      end

      def keep_toolset_handler(name, tool)
        @toolset_handlers[name] = tool if !tool.is_a?(Hash) && tool.respond_to?(:call)
      end

      def toolset_tools(source) = Array(source.respond_to?(:tools) ? source.tools : source.call)

      # The handlers of {#with_tools} tools, and of the toolset tools the
      # last request offered (worked out now when no request has been built,
      # as for a restored chat).
      def tool_handlers
        return @handlers if @toolsets.empty?

        toolset_schemas if @toolset_handlers.nil?
        @toolset_handlers.merge(@handlers)
      end

      def update_settings(**fields)
        @state = @state.with(settings: @state.settings.with(**fields))
        self
      end

      def add_tool(tool)
        schema = ToolSchema.normalize(tool)
        kept = @state.tools.reject { |t| t['name'] == schema['name'] }
        @state = @state.with(tools: [*kept, schema])
        if !tool.is_a?(Hash) && tool.respond_to?(:call)
          @handlers[schema['name']] = tool
        else
          @handlers.delete(schema['name'])
        end
      end
    end
  end
end
