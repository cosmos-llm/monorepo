# frozen_string_literal: true

module Cosmos
  module Llm
    # Redaction of AgentEvents. See {Cosmos::Llm::Observe}.
    module Observe
      # Redacts run events in the Rust +AgentEvent+ serde shape: the
      # string-keyed hashes +Tool::Loop.run(events:)+ writes. A port of the
      # Rust +EventRedactor::redact_event+ (+cosmos-llm-observe/src/events.rs+),
      # so the same event redacts to the same value in both languages.
      #
      # ({EventRedactor} is the older redactor for the +(kind, payload)+
      # +on_event+ callback; this one is what {TraceBuilder} and {Transcript}
      # use.)
      #
      # - Text the model or user wrote (+text_delta+, +thinking_delta+,
      #   +input_delivered+) is lexically redacted; an +error+ message is
      #   masked.
      # - Tool payloads follow the {PayloadPolicy}, and tool names it does not
      #   list become their {Observe.tool_family}. Most tool events name only
      #   a call id, so the redactor remembers each call's tool from
      #   +tool_call_started+ / +tool_call_ready+ / +approval_requested+; a
      #   payload for a call it has not seen is dropped.
      # - Events with no content pass; a type it does not know has every
      #   string in it masked rather than pass unexamined.
      #
      # Not thread-safe: one per stream.
      #
      # @example
      #   r = Cosmos::Llm::Observe::AgentEventRedactor.new
      #   r.redact_event('type' => 'tool_call_ready', 'call_id' => 'c1',
      #                  'name' => 'mcp__crm__lookup', 'input' => { 'email' => 'bob@example.com' })
      #   # => { "type" => "tool_call_ready", "call_id" => "c1", "name" => "mcp",
      #   #      "input" => "[REDACTED:tool_input:mcp]" }
      class AgentEventRedactor
        # The reason codes +session_reseeded+ carries.
        RESEED_REASONS = %w[no_record unsupported backend_changed model_changed cwd_changed missing_cursor
                            conversation_advanced resume_rejected].freeze

        # Event types with no free text in them.
        PASSING = %w[turn_started approval_resolved tool_started usage turn_finished thinking_tokens timeline
                     stream_warning deadline_reached].freeze

        # Stands in for the tool of a call id never announced: matches no
        # policy entry, and its payloads are dropped.
        UNSEEN_TOOL = ''

        # @return [Redactor]
        attr_reader :redactor

        # @return [PayloadPolicy]
        attr_reader :policy

        # @param redactor [Redactor]
        # @param policy [PayloadPolicy]
        def initialize(redactor: Redactor.builtin, policy: PayloadPolicy.builtin)
          @redactor = redactor
          @policy = policy
          @calls = {}
          @counts = {}
        end

        # @return [Hash{String => Integer}] everything redacted so far, by kind
        def counts = Observe.sorted_counts(@counts)

        # Returns a copy of +event+ that is safe to export.
        #
        # @param event [Hash] string or symbol keys
        # @return [Hash] string keys
        def redact_event(event)
          e = Observe.plain_json(event)
          case e['type']
          when 'text_delta', 'thinking_delta', 'input_delivered' then e['text'] = text(e['text'])
          when 'error' then e['message'] = masked(e['message'])
          when 'tool_call_started', 'tool_in_flight' then started(e)
          when 'tool_call_target' then e['path'] = payload_text(tool_of(e['call_id']), :input, e['path'])
          when 'tool_call_args_delta' then e['delta'] = payload_text(tool_of(e['call_id']), :input, e['delta'])
          when 'tool_call_ready' then ready(e)
          when 'approval_requested' then approval(e['request'] ||= {})
          when 'tool_output_delta' then e['chunk'] = payload_text(tool_of(e['call_id']), :output, e['chunk'])
          when 'tool_finished' then outcome(tool_of(e['call_id']), e['result'] ||= {})
          when *PASSING then nil
          else return other(e)
          end
          e
        end

        private

        def started(event)
          @calls[event['call_id'].to_s] = event['name'].to_s
          event['name'] = @policy.safe_tool_name(event['name'].to_s)
          origin(event)
        end

        def ready(event)
          name = event['name'].to_s
          @calls[event['call_id'].to_s] = name
          event['input'] = payload_value(name, :input, event['input'])
          event['name'] = @policy.safe_tool_name(name)
          origin(event)
        end

        def approval(request)
          tool = request['tool'].to_s
          @calls[request['call_id'].to_s] = tool
          request['input'] = payload_value(tool, :input, request['input']) if request.key?('input')
          request['preview'] = payload_value(tool, :input, request['preview']) unless request['preview'].nil?
          request['tool'] = @policy.safe_tool_name(tool)
          origin(request)
        end

        # A backend's own tool name is as untrusted as ours.
        def origin(holder)
          o = holder['origin']
          return unless o.is_a?(Hash) && o['type'] == 'backend' && o['tool']

          o['tool'] = @policy.safe_tool_name(o['tool'].to_s)
        end

        def other(event)
          case event['type']
          when 'input_requested' then input_requested(event['request'] || {})
          when 'input_resolved' then input_resolved(event['response'] || {})
          when 'input_failed' then input_failed(event['error'] || {})
          when 'marker' then (event.dig('marker', 'attrs') || {}).transform_values! { |v| text(v) }
          when 'run_verdict' then verdict(event['verdict'] || {})
          when 'raw' then event['value'] = Observe.placeholder('raw_frame')
          when 'session_reseeded' then reseeded(event)
          else return masked_value(event)
          end
          event
        end

        # The question is the model's words; the schema, default and detail
        # can quote anything.
        def input_requested(request)
          request['prompt'] = text(request['prompt'])
          request['schema'] = masked_value(request['schema']) if request.key?('schema')
          %w[default detail].each { |k| request[k] = masked_value(request[k]) unless request[k].nil? }
        end

        def input_resolved(response)
          response['values'] = masked_value(response['values']) unless response['values'].nil?
        end

        def input_failed(error)
          case error['type']
          when 'declined' then error['reason'] = masked(error['reason']) unless error['reason'].nil?
          when 'invalid' then error['message'] = masked(error['message'])
          end
        end

        def verdict(verdict)
          completion = verdict['completion']
          if completion.is_a?(Hash) && completion['type'] == 'unfinished'
            completion['todos'] = Array(completion['todos']).map { |t| text(t) }
          end
          check = verdict['deliverable']
          return unless check.is_a?(Hash)

          check['path'] = masked(check['path'])
          check['detail'] = masked(check['detail']) unless check['detail'].nil?
        end

        def reseeded(event)
          event['reasons'] = Array(event['reasons']).map do |r|
            RESEED_REASONS.include?(r) ? r : Observe.placeholder('reseed_reason')
          end
        end

        def outcome(tool, result)
          result['spill_path'] = masked(result['spill_path']) unless result['spill_path'].nil?
          case action(tool)
          when :drop then drop_outcome(tool, result)
          when :mask
            result['content'] = Array(result['content']).map { |b| mask_block(b) }
            result['display'] = masked_value(result['display']) unless result['display'].nil?
          end
        end

        def drop_outcome(tool, result)
          count_drop(:output)
          placeholder = Observe.tool_placeholder(tool, :output)
          result['content'] = [{ 'type' => 'text', 'text' => placeholder }]
          result['display'] = placeholder unless result['display'].nil?
        end

        def mask_block(block)
          return block unless block.is_a?(Hash) && block['type'] == 'text'

          block.merge('text' => masked(block['text']))
        end

        def tool_of(call_id) = @calls.fetch(call_id.to_s, UNSEEN_TOOL)

        def action(tool) = tool == UNSEEN_TOOL ? :drop : @policy.action(tool)

        def text(value) = add(*@redactor.redact(value.to_s))

        def masked(value) = add(*@redactor.mask(value.to_s))

        def masked_value(value)
          counts = {}
          out = Observe.mask_value(@redactor, value, counts)
          Observe.merge_counts(@counts, counts)
          out
        end

        def payload_text(tool, direction, value)
          return drop(tool, direction) if action(tool) == :drop

          add(*@policy.redact_text(@redactor, tool, direction, value.to_s))
        end

        def payload_value(tool, direction, value)
          return drop(tool, direction) if action(tool) == :drop

          add(*@policy.redact_value(@redactor, tool, direction, value))
        end

        def drop(tool, direction)
          count_drop(direction)
          Observe.tool_placeholder(tool, direction)
        end

        def count_drop(direction) = Observe.merge_counts(@counts, { "tool_#{direction}" => 1 })

        def add(value, counts)
          Observe.merge_counts(@counts, counts)
          value
        end
      end

      # A deep copy of a JSON-like value with string keys and symbols as
      # strings: what +JSON.parse(JSON.generate(value))+ gives.
      #
      # @api private
      # @param value [Object]
      # @return [Object]
      def self.plain_json(value)
        case value
        when Hash then value.to_h { |k, v| [k.to_s, plain_json(v)] }
        when Array then value.map { |v| plain_json(v) }
        when Symbol then value.to_s
        when String then value.dup
        else value.respond_to?(:to_h) && !value.nil? && !value.is_a?(Numeric) ? plain_json(value.to_h) : value
        end
      end

      # A deep copy of +value+ with every hash's keys sorted, as a Rust
      # +serde_json::Value+ (a +BTreeMap+) serializes.
      #
      # @api private
      # @param value [Object]
      # @return [Object]
      def self.sorted_json(value)
        case value
        when Hash then value.sort_by { |k, _| k.to_s }.to_h { |k, v| [k.to_s, sorted_json(v)] }
        when Array then value.map { |v| sorted_json(v) }
        else value
        end
      end
    end
  end
end
