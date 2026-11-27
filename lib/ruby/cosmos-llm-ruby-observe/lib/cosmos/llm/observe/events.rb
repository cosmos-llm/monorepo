# frozen_string_literal: true

module Cosmos
  module Llm
    # Redaction for tool-loop events. See {Cosmos::Llm::Observe}.
    module Observe
      # Redacts the +(kind, payload)+ events that +Cosmos::Llm::Tool::Loop+
      # passes to its +on_event+ callback, so an exporter or logger behind it
      # only ever sees redacted data.
      #
      # - +:text+ (the assistant's text) is lexically redacted.
      # - +:tool+ (+{ name:, input:, result: }+) follows the {PayloadPolicy}:
      #   input and result pass, are masked, or are dropped, and a tool name
      #   the policy does not list is replaced by its {Observe.tool_family}.
      # - Any other kind has every string in its payload lexically redacted.
      #
      # Counts accumulate across events in {#counts}.
      #
      # @example Put it in front of a logger
      #   redactor = Cosmos::Llm::Observe::EventRedactor.new
      #   Cosmos::Llm::Tool::Loop.run(client: client, tools: tools, user: msg,
      #                               on_event: redactor.wrap(->(kind, payload) { log(kind, payload) }))
      class EventRedactor
        # @param redactor [Redactor]
        # @param policy [PayloadPolicy]
        def initialize(redactor: Redactor.builtin, policy: PayloadPolicy.builtin)
          @redactor = redactor
          @policy = policy
          @counts = {}
          @mutex = Mutex.new
        end

        # @return [Hash{String => Integer}] everything redacted so far, by kind
        def counts
          @mutex.synchronize { Observe.sorted_counts(@counts) }
        end

        # Returns a redacted copy of one event.
        #
        # @param kind [Symbol, String]
        # @param payload [Object]
        # @return [Array(Symbol, Object)] the kind and the redacted payload
        def redact_event(kind, payload)
          kind = kind.to_sym
          out, counts = case kind
                        when :text then @redactor.redact(payload.to_s)
                        when :tool then redact_tool(payload)
                        else redact_strings(payload)
                        end
          @mutex.synchronize { Observe.merge_counts(@counts, counts) }
          [kind, out]
        end

        # Wraps an +on_event+ callback so it receives redacted events.
        #
        # @param callback [#call] receives +(kind, payload)+
        # @return [Proc]
        def wrap(callback)
          ->(kind, payload) { callback.call(*redact_event(kind, payload)) }
        end

        private

        def redact_tool(payload)
          return redact_strings(payload) unless payload.is_a?(Hash)

          name_key = key(payload, :name)
          name = payload[name_key].to_s
          counts = {}
          out = payload.to_h do |k, v|
            case k.to_s
            when 'name' then [k, @policy.safe_tool_name(name)]
            when 'input' then [k, policy_value(name, :input, v, counts)]
            when 'result', 'output' then [k, policy_value(name, :output, v, counts)]
            else [k, redact_strings(v, counts).first]
            end
          end
          [out, counts]
        end

        def policy_value(name, direction, value, counts)
          out, c = @policy.redact_value(@redactor, name, direction, value)
          Observe.merge_counts(counts, c)
          out
        end

        def redact_strings(value, counts = {})
          out = case value
                when String
                  text, c = @redactor.redact(value)
                  Observe.merge_counts(counts, c)
                  text
                when Array then value.map { |v| redact_strings(v, counts).first }
                when Hash then value.transform_values { |v| redact_strings(v, counts).first }
                else value
                end
          [out, counts]
        end

        def key(hash, name)
          hash.key?(name) ? name : name.to_s
        end
      end
    end
  end
end
