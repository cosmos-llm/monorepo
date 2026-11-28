# frozen_string_literal: true

require 'json'
require 'uri'

module Cosmos
  module Llm
    module Observe
      # AG-UI encoding of a run's event stream (lib/TODO/-1135), the Ruby half
      # of the Rust +ag_ui+ module (+cosmos-llm-agent-core/src/ag_ui.rs+).
      #
      # {https://docs.ag-ui.com AG-UI} is the event protocol CopilotKit and
      # other agent frontends read. An {Encoder} lowers each event in the Rust
      # +AgentEvent+ shape (the string-keyed hashes +Tool::Loop.run(events:)+
      # writes, and those +Backend::Normalizer+ produces from a foreign agent)
      # into zero or more {Frame}s: an AG-UI event numbered with a per-run
      # +seq+. The same events give the same frames as the Rust encoder, byte
      # for byte; the +ag_ui_run+ golden checks it.
      #
      # | event | AG-UI |
      # |---|---|
      # | first event of the run | +RUN_STARTED+ (+protocolVersion+ {PROTOCOL_VERSION}) |
      # | +turn_started+ / +turn_finished+ | +STEP_STARTED+ / +STEP_FINISHED+ (+stop+ in +metadata+) |
      # | +text_delta+ | +TEXT_MESSAGE_START+ (assistant), +TEXT_MESSAGE_CONTENT+ |
      # | +thinking_delta+ | +REASONING_START+, +REASONING_MESSAGE_START+, +REASONING_MESSAGE_CONTENT+ |
      # | +tool_call_started+, +tool_in_flight+ | +TOOL_CALL_START+ (a backend origin in +metadata+) |
      # | +tool_call_args_delta+ | +TOOL_CALL_ARGS+ |
      # | +tool_call_ready+ | +TOOL_CALL_ARGS+ (when none streamed), +TOOL_CALL_END+ |
      # | +tool_finished+ | +TOOL_CALL_RESULT+ (+isError+, +display+ in +metadata+) |
      # | +input_delivered+ | a user +TEXT_MESSAGE_*+ |
      # | +approval_requested+ / +approval_resolved+ | +ACTIVITY_SNAPSHOT+ {APPROVAL_ACTIVITY} |
      # | +input_requested+ / +input_resolved+ / +input_failed+ | +ACTIVITY_SNAPSHOT+ {INPUT_ACTIVITY} |
      # | +raw+ | +RAW+ |
      # | the types in {CUSTOM_TYPES} | +CUSTOM+ named +cosmos.<type>+, the whole event as +value+ |
      # | {Encoder#finish} after an unrecovered +error+ | +RUN_ERROR+ |
      # | {Encoder#finish} otherwise | +RUN_FINISHED+ (see below) |
      #
      # +RUN_FINISHED+ carries outcome +interrupt+ while questions or
      # approvals are unanswered, +cancelled+ after an interrupt or abort,
      # and +success+ otherwise.
      #
      # Every known type is listed in {NATIVE_TYPES} or {CUSTOM_TYPES}. A type
      # in neither (one added later) still reaches the client, whole, as
      # +CUSTOM+, rather than being dropped.
      #
      # Text the model or user wrote and tool payloads pass through unchanged.
      # A feed for a browser should normally be redacted: pass
      # +redactor: AgentEventRedactor.new+.
      #
      # Resuming: +seq+ starts at 1 and goes up by exactly one per frame. The
      # encoder does no I/O and reads no clock, so encoding a stored event log
      # again gives the same frames; a client that reconnects with the last
      # +seq+ it saw (SSE +Last-Event-ID+) gets the rest from {.frames_after},
      # or from an {SseBody} built with +after:+.
      #
      # @example
      #   enc = Cosmos::Llm::Observe::AgUi::Encoder.new('thread-1', 'run-1')
      #   frames = enc.encode('type' => 'text_delta', 'text' => 'Hi') + enc.finish
      #   frames.map { |f| AgUi.type_name(f.event) }
      #   # => ["RUN_STARTED", "TEXT_MESSAGE_START", "TEXT_MESSAGE_CONTENT", "TEXT_MESSAGE_END", "RUN_FINISHED"]
      module AgUi
        # The AG-UI spec version followed (+https://ag-ui.com/spec/1.0/schema.json+).
        PROTOCOL_VERSION = '1.0'

        # The +activityType+ of approval prompts.
        APPROVAL_ACTIVITY = 'cosmos.approval'

        # The +activityType+ of typed questions (lib/TODO/-1134).
        INPUT_ACTIVITY = 'cosmos.input_request'

        # The prefix of every +CUSTOM+ event name the encoder sends.
        CUSTOM_PREFIX = 'cosmos.'

        # Event types that map to native AG-UI events.
        NATIVE_TYPES = %w[turn_started turn_finished text_delta thinking_delta tool_call_started tool_in_flight
                          tool_call_args_delta tool_call_ready tool_finished input_delivered approval_requested
                          approval_resolved input_requested input_resolved input_failed raw].freeze

        # Event types sent as +CUSTOM+ +cosmos.<type>+ by design: AG-UI has
        # nothing that fits. +error+, +usage+, +retry_decided+, +run_verdict+
        # and +timeline+ also feed the run's last frame.
        CUSTOM_TYPES = %w[thinking_tokens tool_call_target tool_started tool_output_delta usage loop_warned
                          loop_halted stream_warning marker deadline_reached session_reseeded error retry_decided
                          run_verdict timeline].freeze

        # Every event type the encoder knows.
        EVENT_TYPES = (NATIVE_TYPES + CUSTOM_TYPES).freeze

        # The tool name used when a call's events arrive before its name.
        UNKNOWN_TOOL = 'unknown'

        # Response headers for an AG-UI Server-Sent Events stream.
        SSE_HEADERS = { 'content-type' => 'text/event-stream', 'cache-control' => 'no-cache',
                        'x-accel-buffering' => 'no' }.freeze

        # One AG-UI event and its place in the run. +event+ is the event's
        # JSON object (string keys, AG-UI's camelCase names).
        Frame = Data.define(:seq, :event) do
          # @param hash [Hash] +{"seq" => 1, "event" => {...}}+
          # @return [Frame]
          def self.from_h(hash)
            new(seq: Integer(hash.fetch('seq') { hash[:seq] }), event: Observe.plain_json(hash.fetch('event') do
              hash[:event]
            end))
          end

          # @return [Hash] the Rust +AgUiFrame+ serde shape
          def to_h = { 'seq' => seq, 'event' => event }

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @return [String] the AG-UI +type+, such as +"TEXT_MESSAGE_START"+
          def type = event['type']

          # The frame as one Server-Sent Events message: +id+ is +seq+, +data+
          # the event's JSON. AG-UI's HTTP transport reads only +data+; the
          # +id+ lets a browser resume with +Last-Event-ID+.
          #
          # @return [String]
          def to_sse = "id: #{seq}\ndata: #{JSON.generate(event)}\n\n"
        end

        # The frames after +seq+, for a client that reconnects having seen
        # +seq+. +frames+ must be in order; +seq = 0+ gives them all.
        #
        # @param frames [Array<Frame>]
        # @param seq [Integer]
        # @return [Array<Frame>]
        def self.frames_after(frames, seq)
          start = frames.bsearch_index { |f| f.seq > seq } || frames.size
          frames[start..]
        end

        # @param event [Hash] an AG-UI event
        # @return [String]
        def self.type_name(event) = event['type'].to_s

        # The last +seq+ a reconnecting client saw: the +Last-Event-ID+
        # header, else a +last_event_id+ (or +after+) query parameter, else 0.
        #
        # @param env [Hash] a Rack env
        # @return [Integer]
        def self.last_event_id(env)
          raw = env['HTTP_LAST_EVENT_ID']
          if raw.nil? || raw.to_s.strip.empty?
            query = URI.decode_www_form(env['QUERY_STRING'].to_s).to_h
            raw = query['last_event_id'] || query['after']
          end
          [Integer(raw.to_s.strip, 10), 0].max
        rescue ArgumentError
          0
        end

        # A Rack response for +body+: +[200, SSE_HEADERS, body]+.
        #
        # @param body [SseBody]
        # @return [Array(Integer, Hash, SseBody)]
        def self.rack_response(body) = [200, SSE_HEADERS.dup, body]

        # Lowers events into AG-UI frames for one run. Not thread-safe: one
        # per run. See {AgUi} for the mapping.
        class Encoder
          # @return [String]
          attr_reader :thread_id, :run_id

          # @return [Integer] the +seq+ of the last frame produced; 0 before the first
          attr_reader :seq

          # @return [#redact_event, nil]
          attr_reader :redactor

          # @param thread_id [String] the conversation
          # @param run_id [String] this run
          # @param redactor [#redact_event, nil] applied to every event before
          #   encoding, e.g. an {AgentEventRedactor}
          def initialize(thread_id, run_id, redactor: nil)
            @thread_id = thread_id.to_s
            @run_id = run_id.to_s
            @redactor = redactor
            @seq = 0
            @next_id = 0
            @started = false
            @finished = false
            @attempt = 1
            @step = nil
            @text = nil
            @last_text = nil
            @reasoning = nil
            @calls = {}
            @approvals = []
            @inputs = []
            @error = nil
            @verdict = nil
            @timeline = nil
            @usage = nil
            @last_stop = nil
          end

          # @return [Boolean] whether {#finish} has sent the run's last frame
          def finished? = @finished

          # Encodes every event, then {#finish}es.
          #
          # @param events [Enumerable<Hash>]
          # @return [Array<Frame>]
          def encode_all(events)
            events.flat_map { |e| encode(e) } + finish
          end

          # A +CUSTOM+ event named +name+, for things outside the event
          # stream. Starts the run if needed.
          #
          # @param name [String]
          # @param value [Object] JSON-like
          # @return [Array<Frame>]
          def custom(name, value)
            out = []
            start_run(out)
            push(out,
                 { 'type' => 'CUSTOM', 'name' => name.to_s, 'value' => Observe.sorted_json(Observe.plain_json(value)) })
            out
          end

          # Lowers one event.
          #
          # @param event [Hash] an event in the Rust +AgentEvent+ shape (string or symbol keys)
          # @return [Array<Frame>]
          def encode(event)
            event = Observe.plain_json(event)
            event = Observe.plain_json(@redactor.redact_event(event)) if @redactor
            out = []
            start_run(out)
            lower(out, event)
            out
          end

          # Closes whatever is open and sends the run's last frame:
          # +RUN_ERROR+ when the last attempt failed, otherwise
          # +RUN_FINISHED+. Calling it again returns nothing.
          #
          # @return [Array<Frame>]
          def finish
            return [] if @finished

            out = []
            start_run(out)
            close_content(out)
            close_calls(out)
            close_step(out, nil)
            usage = @usage && [token_usage(@usage)]
            push(out, @error ? run_error(usage) : run_finished(usage))
            @error = nil
            @finished = true
            out
          end

          private

          def lower(out, event)
            case event['type']
            when 'turn_started' then turn_started(out, event)
            when 'text_delta' then text_delta(out, event)
            when 'thinking_delta' then thinking_delta(out, event)
            when 'tool_call_started', 'tool_in_flight' then call_started(out, event)
            when 'tool_call_args_delta' then args_delta(out, event)
            when 'tool_call_ready' then call_ready(out, event)
            when 'approval_requested' then approval_requested(out, event)
            when 'approval_resolved' then approval_resolved(out, event)
            when 'input_requested' then input_requested(out, event)
            when 'input_resolved' then input_closed(out, event, 'status' => 'resolved', 'response' => event['response'])
            when 'input_failed' then input_closed(out, event, 'status' => 'failed', 'error' => event['error'])
            when 'tool_finished' then tool_finished(out, event)
            when 'input_delivered' then input_delivered(out, event)
            when 'turn_finished' then turn_finished(out, event)
            when 'raw' then push(out,
                                 { 'type' => 'RAW', 'event' => sorted(event['value']),
                                   'source' => event['source'].to_s })
            when *CUSTOM_TYPES then custom_event(out, event)
            else push_custom(out, event)
            end
          end

          def turn_started(out, event)
            close_content(out)
            close_step(out, nil)
            name = step_name(event['turn'])
            @step = name
            @last_text = nil
            push(out, { 'type' => 'STEP_STARTED', 'stepName' => name }, 'turn' => event['turn'])
          end

          def text_delta(out, event)
            close_reasoning(out)
            text = event['text'].to_s
            return if text.empty?

            id = open_text(out, 'assistant')
            push(out, { 'type' => 'TEXT_MESSAGE_CONTENT', 'messageId' => id, 'delta' => text })
          end

          def thinking_delta(out, event)
            close_text(out)
            text = event['text'].to_s
            return if text.empty?

            id = open_reasoning(out)
            push(out, { 'type' => 'REASONING_MESSAGE_CONTENT', 'messageId' => id, 'delta' => text })
          end

          def call_started(out, event)
            close_content(out)
            id = event['call_id'].to_s
            return push_custom(out, event) if call(id)[:started]

            start_call(out, id, event['name'].to_s, event['origin'])
          end

          def args_delta(out, event)
            close_content(out)
            id = event['call_id'].to_s
            start_call(out, id, UNKNOWN_TOOL, nil)
            delta = event['delta'].to_s
            return if delta.empty?

            call(id)[:args_sent] = true
            push(out, { 'type' => 'TOOL_CALL_ARGS', 'toolCallId' => id, 'delta' => delta })
          end

          def call_ready(out, event)
            close_content(out)
            id = event['call_id'].to_s
            start_call(out, id, event['name'].to_s, event['origin'])
            return push_custom(out, event) if call(id)[:ended]

            unless call(id)[:args_sent]
              call(id)[:args_sent] = true
              push(out, { 'type' => 'TOOL_CALL_ARGS', 'toolCallId' => id,
                          'delta' => JSON.generate(sorted(event.fetch('input', nil))) })
            end
            end_call(out, id)
          end

          def custom_event(out, event)
            case event['type']
            when 'usage' then @usage = event['total']
            when 'error'
              close_content(out)
              @error = [event['message'].to_s, event['retryable'] == true]
            when 'retry_decided' then retried(event['decision'])
            when 'run_verdict' then @verdict = event['verdict']
            when 'timeline' then @timeline = event['timeline']
            end
            push_custom(out, event)
          end

          # Another attempt follows in the same AG-UI run when the decision
          # waits before one (+retry+ or +resume+).
          def retried(decision)
            return unless decision.is_a?(Hash) && %w[retry resume].include?(decision['type'])

            @error = nil
            @attempt += 1
          end

          def approval_requested(out, event)
            close_content(out)
            request = event['request'] || {}
            call_id = request['call_id'].to_s
            @approvals.reject! { |a| a['call_id'].to_s == call_id }
            @approvals << request
            push(out,
                 activity(approval_id(call_id), APPROVAL_ACTIVITY, { 'status' => 'pending', 'request' => request }))
          end

          def approval_resolved(out, event)
            call_id = event['call_id'].to_s
            request = take(@approvals) { |a| a['call_id'].to_s == call_id }
            content = { 'status' => 'resolved', 'decision' => event['decision'] }
            content['request'] = request if request
            push(out, activity(approval_id(call_id), APPROVAL_ACTIVITY, content, replace: true))
          end

          def input_requested(out, event)
            close_content(out)
            request = event['request'] || {}
            id = request['id'].to_s
            @inputs.reject! { |r| r['id'].to_s == id }
            @inputs << request
            push(out, activity(input_id(id), INPUT_ACTIVITY, { 'status' => 'pending', 'request' => request }))
          end

          def input_closed(out, event, content)
            id = event['request_id'].to_s
            request = take(@inputs) { |r| r['id'].to_s == id }
            content['request'] = request if request
            push(out, activity(input_id(id), INPUT_ACTIVITY, content, replace: true))
          end

          def tool_finished(out, event)
            close_content(out)
            id = event['call_id'].to_s
            start_call(out, id, UNKNOWN_TOOL, nil)
            end_call(out, id)
            result = event['result'] || {}
            kind = { 'type' => 'TOOL_CALL_RESULT', 'messageId' => "#{@run_id}-result-#{id}", 'toolCallId' => id,
                     'content' => AgUi.result_content(result), 'role' => 'tool' }
            push(out, kind, AgUi.result_metadata(result))
          end

          def input_delivered(out, event)
            close_content(out)
            id = open_text(out, 'user')
            text = event['text'].to_s
            push(out, { 'type' => 'TEXT_MESSAGE_CONTENT', 'messageId' => id, 'delta' => text }) unless text.empty?
            close_text(out)
          end

          def turn_finished(out, event)
            close_content(out)
            close_calls(out)
            @last_stop = event['stop']
            unless @step
              @step = step_name(event['turn'])
              push(out, { 'type' => 'STEP_STARTED', 'stepName' => @step })
            end
            close_step(out, { 'turn' => event['turn'], 'stop' => event['stop'] })
          end

          def run_error(usage)
            message, retryable = @error
            kind = { 'type' => 'RUN_ERROR', 'message' => message, 'code' => retryable ? 'retryable' : 'failed' }
            kind['usage'] = usage if usage
            kind
          end

          def run_finished(usage)
            result = {}
            result['verdict'] = @verdict if @verdict
            result['timeline'] = @timeline if @timeline
            kind = { 'type' => 'RUN_FINISHED', 'threadId' => @thread_id, 'runId' => @run_id }
            kind['result'] = sorted(result) unless result.empty?
            kind['outcome'] = outcome
            kind['usage'] = usage if usage
            kind
          end

          def outcome
            interrupts = @inputs.map do |r|
              i = { 'id' => r['id'].to_s, 'reason' => 'input_required', 'message' => r['prompt'].to_s }
              i['responseSchema'] = sorted(r['schema']) unless r['schema'].nil?
              i
            end
            interrupts += @approvals.map do |a|
              { 'id' => approval_id(a['call_id']), 'reason' => 'approval_required', 'message' => "Allow #{a['tool']}?",
                'toolCallId' => a['call_id'].to_s }
            end
            return { 'type' => 'interrupt', 'interrupts' => interrupts } unless interrupts.empty?

            stop = @last_stop.is_a?(Hash) ? @last_stop['type'] : @last_stop
            %w[interrupted aborted].include?(stop.to_s) ? { 'type' => 'cancelled' } : { 'type' => 'success' }
          end

          def token_usage(total)
            total = {} unless total.is_a?(Hash)
            n = ->(k) { total[k].to_i }
            { 'inputTokens' => n['prompt_tokens'], 'outputTokens' => n['completion_tokens'],
              'totalTokens' => n['total_tokens'], 'reasoningTokens' => n['reasoning_tokens'],
              'cachedInputTokens' => n['cache_read_tokens'], 'cacheWriteInputTokens' => n['cache_write_tokens'] }
          end

          def push(out, kind, metadata = nil)
            @seq += 1
            event = kind.dup
            event['metadata'] = sorted(metadata) if metadata.is_a?(Hash)
            out << Frame.new(seq: @seq, event: event.freeze)
          end

          # +CUSTOM+ named +cosmos.<type>+, carrying the whole event.
          def push_custom(out, event)
            type = event['type'].is_a?(String) ? event['type'] : 'event'
            push(out, { 'type' => 'CUSTOM', 'name' => "#{CUSTOM_PREFIX}#{type}", 'value' => sorted(event) })
          end

          def start_run(out)
            return if @started

            @started = true
            push(out, { 'type' => 'RUN_STARTED', 'threadId' => @thread_id, 'runId' => @run_id,
                        'protocolVersion' => PROTOCOL_VERSION })
          end

          def step_name(turn) = @attempt > 1 ? "attempt #{@attempt} turn #{turn}" : "turn #{turn}"

          def close_step(out, metadata)
            return unless @step

            name = @step
            @step = nil
            push(out, { 'type' => 'STEP_FINISHED', 'stepName' => name }, metadata)
          end

          def fresh_id(what)
            @next_id += 1
            "#{@run_id}-#{what}-#{@next_id}"
          end

          def approval_id(call_id) = "#{@run_id}-approval-#{call_id}"

          def input_id(request_id) = "#{@run_id}-input-#{request_id}"

          def activity(message_id, type, content, replace: false)
            kind = { 'type' => 'ACTIVITY_SNAPSHOT', 'messageId' => message_id, 'activityType' => type,
                     'content' => sorted(content) }
            kind['replace'] = true if replace
            kind
          end

          def open_text(out, role)
            return @text if @text

            id = fresh_id('msg')
            push(out, { 'type' => 'TEXT_MESSAGE_START', 'messageId' => id, 'role' => role })
            @last_text = id if role == 'assistant'
            @text = id
          end

          def close_text(out)
            return unless @text

            id = @text
            @text = nil
            push(out, { 'type' => 'TEXT_MESSAGE_END', 'messageId' => id })
          end

          def open_reasoning(out)
            return @reasoning if @reasoning

            id = fresh_id('reasoning')
            push(out, { 'type' => 'REASONING_START', 'messageId' => id })
            push(out, { 'type' => 'REASONING_MESSAGE_START', 'messageId' => id, 'role' => 'reasoning' })
            @reasoning = id
          end

          def close_reasoning(out)
            return unless @reasoning

            id = @reasoning
            @reasoning = nil
            push(out, { 'type' => 'REASONING_MESSAGE_END', 'messageId' => id })
            push(out, { 'type' => 'REASONING_END', 'messageId' => id })
          end

          def close_content(out)
            close_text(out)
            close_reasoning(out)
          end

          # Calls in order of arrival, so dangling ones close in a stable order.
          def call(id) = @calls[id] ||= { started: false, args_sent: false, ended: false }

          # Sends +TOOL_CALL_START+ unless the call has started.
          def start_call(out, id, name, origin)
            state = call(id)
            return if state[:started]

            state[:started] = true
            kind = { 'type' => 'TOOL_CALL_START', 'toolCallId' => id, 'toolCallName' => name }
            kind['parentMessageId'] = @last_text if @last_text
            native = origin.nil? || (origin.is_a?(Hash) && origin['type'] == 'native')
            push(out, kind, native ? nil : { 'origin' => origin })
          end

          def end_call(out, id)
            state = call(id)
            return if state[:ended]

            state[:ended] = true
            push(out, { 'type' => 'TOOL_CALL_END', 'toolCallId' => id })
          end

          # Ends every call that started and never ended, such as one cut off
          # by an interrupt.
          def close_calls(out)
            @calls.each { |id, c| end_call(out, id) if c[:started] && !c[:ended] }
          end

          def take(items, &)
            at = items.index(&)
            at && items.delete_at(at)
          end

          def sorted(value) = Observe.sorted_json(value)
        end

        # A string when a tool result is all text, AG-UI content parts
        # otherwise.
        #
        # @api private
        # @param result [Hash] a +ToolOutcome+ hash
        # @return [String, Array<Hash>]
        def self.result_content(result)
          blocks = Array(result['content'])
          return blocks.map { |b| b['text'].to_s }.join if blocks.all? { |b| b.is_a?(Hash) && b['type'] == 'text' }

          blocks.map { |b| content_part(b) }
        end

        # @api private
        def self.content_part(block)
          source = block.is_a?(Hash) && block['type'] == 'image' ? block['source'] || {} : nil
          if block.is_a?(Hash) && block['type'] == 'text'
            { 'type' => 'text', 'text' => block['text'].to_s }
          elsif source && source['type'] == 'base64'
            { 'type' => 'image',
              'source' => { 'type' => 'data', 'value' => source['data'], 'mimeType' => source['media_type'] } }
          elsif source && source['type'] == 'url'
            { 'type' => 'image', 'source' => { 'type' => 'url', 'value' => source['url'] } }
          else
            # No AG-UI part fits a nested tool block or reasoning; keep it
            # readable as text rather than lose it.
            { 'type' => 'text', 'text' => JSON.generate(Observe.sorted_json(block)) }
          end
        end

        # @api private
        def self.result_metadata(result)
          m = { 'isError' => result['is_error'] == true }
          m['display'] = result['display'] unless result['display'].nil?
          m['truncated'] = true if result['truncated'] == true
          m['spillPath'] = result['spill_path'] unless result['spill_path'].nil?
          m
        end

        # A Rack response body that streams a run as AG-UI Server-Sent
        # Events. It encodes +events+ (any +#each+ that yields event hashes:
        # an array, a stored log, or an Enumerator over a live queue) as they
        # come, then sends the run's last frame. With +after:+, frames up to
        # that +seq+ are skipped, so a reconnecting client resumes where it
        # left off; because encoding is deterministic, the same stored events
        # give the same numbering.
        #
        # Rack calls {#each} and then {#close}; {#close} runs the +on_close+
        # hook (to stop a producer when the client goes away).
        #
        # @example A plain Rack app
        #   app = lambda do |env|
        #     after = Cosmos::Llm::Observe::AgUi.last_event_id(env)
        #     body = Cosmos::Llm::Observe::AgUi::SseBody.new(RUNS.events('run-1'), thread_id: 't', run_id: 'run-1',
        #                                                    after: after)
        #     Cosmos::Llm::Observe::AgUi.rack_response(body)
        #   end
        class SseBody
          # @return [Encoder]
          attr_reader :encoder

          # @return [Integer] frames with a +seq+ up to this are skipped
          attr_reader :after

          # @param events [#each] event hashes in the Rust +AgentEvent+ shape
          # @param thread_id [String]
          # @param run_id [String]
          # @param after [Integer] the last +seq+ the client saw
          # @param redactor [#redact_event, nil] see {Encoder#initialize}
          # @param encoder [Encoder, nil] an encoder to use instead of a new one
          # @param heartbeat [Boolean] send an SSE comment (+": ok"+) first, so
          #   proxies flush headers before the first event
          # @param on_close [#call, nil] called once by {#close}
          def initialize(events, thread_id: nil, run_id: nil, after: 0, redactor: nil, encoder: nil,
                         heartbeat: false, on_close: nil)
            @events = events
            @encoder = encoder || Encoder.new(thread_id, run_id, redactor: redactor)
            @after = Integer(after)
            @heartbeat = heartbeat
            @on_close = on_close
            @closed = false
          end

          # Streams the frames as SSE messages.
          #
          # @yieldparam chunk [String] one SSE message
          # @return [void]
          def each(&block)
            return enum_for(:each) unless block_given?

            yield ": ok\n\n" if @heartbeat
            @events.each do |event|
              send_frames(@encoder.encode(event), &block)
            end
            send_frames(@encoder.finish, &block)
          end

          # Runs the +on_close+ hook once.
          #
          # @return [void]
          def close
            return if @closed

            @closed = true
            @on_close&.call
          end

          # @return [Boolean]
          def closed? = @closed

          private

          def send_frames(frames)
            frames.each { |f| yield f.to_sse if f.seq > @after }
          end
        end
      end
    end
  end
end
