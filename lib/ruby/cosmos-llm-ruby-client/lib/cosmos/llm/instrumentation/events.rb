# frozen_string_literal: true

module Cosmos
  module Llm
    # Event IRs for the instrumentation bus. See {Cosmos::Llm::Instrumentation}.
    module Instrumentation
      # Reads +key+ from a hash with string or symbol keys.
      #
      # @api private
      def self.fetch(hash, key)
        hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym]
      end

      # @api private
      def self.plain(value)
        case value
        when Symbol then value.to_s
        when Data then value.to_h
        else value
        end
      end

      # +to_h+ / +from_h+ for the payload IRs {.payload} defines.
      #
      # @api private
      module PayloadIR
        def self.included(base) = base.extend(ClassMethods)

        # @api private
        module ClassMethods
          # @return [Array<Symbol>] fields +from_h+ reads back as symbols
          def symbol_fields = []

          # @param hash [Hash] string or symbol keys
          def from_h(hash)
            values = members.to_h { |f| [f, Instrumentation.fetch(hash, f)] }
            symbol_fields.each { |f| values[f] = values[f]&.to_sym }
            new(**values)
          end
        end

        # @return [Hash] string keys, nil fields left out, symbols as strings
        def to_h = members.to_h { |f| [f.to_s, Instrumentation.plain(public_send(f))] }.compact

        def to_json(*args) = to_h.to_json(*args)
      end

      # Defines a payload IR: a +Data+ class whose fields all default to
      # nil, with {PayloadIR}'s +to_h+ and +from_h+.
      #
      # @api private
      # @param fields [Array<Symbol>]
      # @param symbols [Array<Symbol>] fields read back as symbols by +from_h+
      # @return [Class]
      def self.payload(*fields, symbols: [], &block)
        klass = Data.define(*fields) do
          include PayloadIR

          def initialize(**given)
            super(**self.class.members.to_h { |f| [f, nil] }.merge(given))
          end
        end
        klass.define_singleton_method(:symbol_fields) { symbols }
        klass.class_eval(&block) if block
        klass
      end

      # One model request through {Client} (+completion+, +chat+, +stream+,
      # +reply+, +embed+), sent once it has finished, retries included.
      #
      # Metadata only: counts, never the messages.
      #
      # @!attribute [r] operation
      #   @return [Symbol] +:completion+, +:stream+ or +:embedding+
      # @!attribute [r] provider
      #   @return [String, nil] the provider slug
      # @!attribute [r] model
      #   @return [String, nil]
      # @!attribute [r] stream
      #   @return [Boolean]
      # @!attribute [r] messages
      #   @return [Integer, nil] how many messages were sent
      # @!attribute [r] tools
      #   @return [Integer, nil] how many tools were offered
      # @!attribute [r] status
      #   @return [Symbol] +:ok+ or +:error+
      # @!attribute [r] error
      #   @return [String, nil] the error's class name, never its message
      # @!attribute [r] finish_reason
      #   @return [String, nil] when the reply is a {Message}
      # @!attribute [r] duration_ms
      #   @return [Integer]
      RequestEvent = payload(:operation, :provider, :model, :stream, :messages, :tools, :status, :error,
                             :finish_reason, :duration_ms, symbols: %i[operation status])

      # Tokens and cost of one request, after its {RequestEvent}.
      #
      # @!attribute [r] usage
      #   @return [Usage]
      UsageEvent = payload(:provider, :model, :usage) do
        def self.from_h(hash)
          usage = Instrumentation.fetch(hash, :usage)
          new(provider: Instrumentation.fetch(hash, :provider), model: Instrumentation.fetch(hash, :model),
              usage: usage && Usage.coerce(usage))
        end
      end

      # One failed HTTP attempt and what the retrier does next. Mirrors the
      # Rust +AgentEvent::RetryDecided+ for the transport: +decision+ is
      # +:retry+ or +:stop+, the other fields come from
      # {Transport::Attempt} and {Transport::Decision}.
      #
      # @!attribute [r] host
      #   @return [String, nil] the host only: no path, no query
      # @!attribute [r] attempt
      #   @return [Integer] the attempt that failed, from 1
      # @!attribute [r] error
      #   @return [String] the status (+"429"+) or the error's class name
      # @!attribute [r] stopped_because
      #   @return [Symbol, nil] see {Transport::Decision#stopped_because}
      RetryEvent = payload(:host, :attempt, :error, :decision, :delay_ms, :honored_retry_after, :stopped_because,
                           symbols: %i[decision stopped_because])

      # One tool call a {Chat} ran. The input and the result are not part
      # of it, only their sizes.
      #
      # @!attribute [r] name
      #   @return [String] the tool's name as registered. An exporter that
      #     sends events out of the process should map it through
      #     +Cosmos::Llm::Observe::PayloadPolicy#safe_tool_name+
      # @!attribute [r] status
      #   @return [Symbol] +:ok+ or +:error+ (the tool raised)
      # @!attribute [r] error
      #   @return [String, nil] the class of what the tool raised
      ToolCallEvent = payload(:call_id, :name, :status, :error, :input_bytes, :output_bytes, :duration_ms,
                              symbols: %i[status])

      # A reply asked for more tool calls than the call cap allows
      # ({Chat#with_tool_options} +calls:+). The calls over it were not
      # run; each got an error result telling the model so.
      #
      # @!attribute [r] requested
      #   @return [Integer] calls the reply made
      # @!attribute [r] allowed
      #   @return [Integer] the cap
      # @!attribute [r] capped
      #   @return [Integer] calls answered without running
      ToolCallsCappedEvent = payload(:provider, :model, :requested, :allowed, :capped) do
        # Sends the event: a reply made +requested+ calls and only
        # +allowed+ ran.
        #
        # @api private
        # @param requested [Integer]
        # @param allowed [Integer]
        # @param provider [String, Symbol, nil]
        # @param model [String, nil]
        # @return [Event, nil]
        def self.emit(requested:, allowed:, provider: nil, model: nil)
          Instrumentation.emit('tool_calls_capped') do
            new(provider: provider&.to_s, model: model, requested: requested, allowed: allowed,
                capped: requested - allowed)
          end
        end
      end

      # A {Chat} request whose history its {ContextBudget} cut: results
      # truncated, and earlier results left out. Counts only.
      #
      # @!attribute [r] tokens_before
      #   @return [Integer] the estimated request size before
      # @!attribute [r] tokens_after
      #   @return [Integer] the estimated request size sent
      # @!attribute [r] truncated
      #   @return [Integer] tool results cut to their head and tail
      # @!attribute [r] left_out
      #   @return [Integer] earlier tool results replaced by a note
      ContextTrimmedEvent = payload(:tokens_before, :tokens_after, :truncated, :left_out)

      # One {Chat#complete} (and so one {Chat#ask}): every request and tool
      # round it made.
      #
      # @!attribute [r] steps
      #   @return [Integer] requests made
      # @!attribute [r] stop
      #   @return [Symbol, nil] +:done+ (the model stopped calling tools),
      #     +:tool_calls+ (calls left for the caller, or the +max_steps+ cap),
      #     or nil when it raised
      ChatEvent = payload(:chat_id, :provider, :model, :steps, :stop, :status, :error, :duration_ms,
                          symbols: %i[stop status])

      # One move to a fallback model, or one retry of the same model
      # without a parameter it rejected ({Chat#with_fallbacks}). Sent before
      # the next attempt; that attempt's +request+ event follows.
      #
      # @!attribute [r] from_model
      #   @return [String] the model that failed
      # @!attribute [r] to_model
      #   @return [String] the model tried next (+from_model+ for a retry
      #     without a parameter)
      # @!attribute [r] attempt
      #   @return [Integer] the failed attempt within this request, from 1
      # @!attribute [r] error
      #   @return [String] the error's class name, never its message
      # @!attribute [r] category
      #   @return [Symbol] its {Failure} category
      # @!attribute [r] dropped_parameter
      #   @return [String, nil] the setting left out of the retry
      # @!attribute [r] health_marked
      #   @return [Boolean] whether the failed model was marked degraded
      FallbackEvent = payload(:from_provider, :from_model, :to_provider, :to_model, :attempt, :error, :category,
                              :dropped_parameter, :health_marked, symbols: %i[category])

      # A {Chat} verb stopped by a cancel ({ChatCancel}). Sent after the
      # history was settled, before {CancelledError} is raised.
      #
      # @!attribute [r] stage
      #   @return [Symbol] +:request+ (before or during a request, a retry
      #     backoff included), +:stream+ (while a reply streamed) or +:tools+
      # @!attribute [r] kept_partial
      #   @return [Boolean] whether streamed text was kept as a message
      # @!attribute [r] closed_calls
      #   @return [Integer] tool calls given a cancelled result
      CancelledEvent = payload(:stage, :kept_partial, :closed_calls, symbols: %i[stage])

      # A prompt digest and how it drifted from the previous one, the Rust
      # +Record::PromptDigest { digest, drift }+ (+cosmos-llm-agent-core+).
      # Sent by {Chat#report_prompt_digest} and {Chat#with_prompt_plan}
      # (+lib/TODO/-1101+ item 5). Both fields are the Rust serde hashes of
      # the context gem's +PlanDigest+ and +CacheDrift+: section kinds,
      # labels, hashes and byte counts, never section text.
      #
      # @!attribute [r] digest
      #   @return [Hash] +{"whole", "sections" => [{"kind", "label"?, "hash", "bytes"}]}+
      # @!attribute [r] drift
      #   @return [Hash] +{"status" => "hit"}+, or +{"status" => "miss", "reason", "changed"?}+
      PromptDigestEvent = payload(:digest, :drift)

      # An MCP server connection changing state (+cosmos-llm-mcp+): never
      # tool inputs, results or URLs.
      #
      # @!attribute [r] server
      #   @return [String] the server's name
      # @!attribute [r] transport
      #   @return [Symbol] +:stdio+ or +:http+
      # @!attribute [r] status
      #   @return [Symbol] +:connected+, +:outage+ (its tools are left out
      #     until +retry_in_ms+ has passed) or +:closed+
      # @!attribute [r] tools
      #   @return [Integer, nil] tools offered, when connected
      # @!attribute [r] error
      #   @return [String, nil] the error class, on an outage
      # @!attribute [r] retry_in_ms
      #   @return [Integer, nil] the backoff, on an outage
      McpServerEvent = payload(:server, :transport, :status, :tools, :error, :retry_in_ms, :duration_ms,
                               symbols: %i[transport status])

      # A run's lifecycle marks and phases ({RunTimeline}), sent once as a
      # +Tool::Loop+ run ends, a failed one included (the Rust
      # +AgentEvent::Timeline+). Times and call ids only, no content.
      #
      # @!attribute [r] timeline
      #   @return [RunTimeline]
      TimelineEvent = payload(:timeline) do
        def self.from_h(hash)
          timeline = Instrumentation.fetch(hash, :timeline)
          new(timeline: timeline.is_a?(Hash) ? RunTimeline.from_h(timeline) : timeline)
        end

        # @return [Hash] the timeline in its serde shape
        def to_h = { 'timeline' => timeline&.to_h }.compact

        # Sends the event.
        #
        # @api private
        # @param timeline [RunTimeline]
        # @return [Event, nil]
        def self.emit(timeline) = Instrumentation.emit('timeline') { new(timeline: timeline) }
      end

      # Event names and their payload IRs.
      PAYLOADS = {
        'request' => RequestEvent,
        'usage' => UsageEvent,
        'retry_decided' => RetryEvent,
        'tool_call' => ToolCallEvent,
        'tool_calls_capped' => ToolCallsCappedEvent,
        'context_trimmed' => ContextTrimmedEvent,
        'chat' => ChatEvent,
        'fallback' => FallbackEvent,
        'cancelled' => CancelledEvent,
        'prompt_digest' => PromptDigestEvent,
        'mcp_server' => McpServerEvent,
        'timeline' => TimelineEvent
      }.freeze

      # Version of the {Event#to_h} envelope.
      EVENT_V = 1

      # What a subscriber receives: the event's name, when it was sent, the
      # context it was sent in ({Instrumentation.with_context}: +chat_id+,
      # +turn+) and its payload IR.
      #
      # Serde shape:
      #
      #   {"v": 1, "name": "usage", "timestamp_ms": 1764000000000,
      #    "context": {"chat_id": "..."}, "payload": {"usage": {...}}}
      #
      # @!attribute [r] name
      #   @return [String] a key of {PAYLOADS}
      # @!attribute [r] timestamp_ms
      #   @return [Integer, nil] Unix milliseconds
      # @!attribute [r] context
      #   @return [Hash{String => Object}]
      # @!attribute [r] payload
      #   @return [Data] the IR for +name+
      Event = Data.define(:name, :timestamp_ms, :context, :payload) do
        def initialize(name:, payload:, timestamp_ms: nil, context: {})
          super(name: name.to_s, payload: payload, timestamp_ms: timestamp_ms,
                context: (context || {}).to_h.transform_keys(&:to_s).compact.freeze)
        end

        # @param hash [Hash] the {#to_h} shape
        # @return [Event]
        # @raise [ArgumentError] for a newer envelope or an unknown name
        def self.from_h(hash)
          h = hash.to_h.transform_keys(&:to_s)
          raise ArgumentError, "event envelope v#{h['v']} is newer than #{EVENT_V}" if h['v'].to_i > EVENT_V

          new(name: h['name'], timestamp_ms: h['timestamp_ms'], context: h['context'],
              payload: payload_class(h['name']).from_h(h['payload'] || {}))
        end

        # @api private
        def self.payload_class(name)
          PAYLOADS.fetch(name.to_s) { raise ArgumentError, "unknown event #{name.inspect}" }
        end

        # @return [Hash] string keys; an empty context is left out
        def to_h
          { 'v' => EVENT_V, 'name' => name, 'timestamp_ms' => timestamp_ms,
            'context' => context.empty? ? nil : context, 'payload' => payload.to_h }.compact
        end

        def to_json(*args) = to_h.to_json(*args)

        # Reads a payload field: +event[:model]+.
        def [](field) = payload.public_send(field)
      end
    end
  end
end
