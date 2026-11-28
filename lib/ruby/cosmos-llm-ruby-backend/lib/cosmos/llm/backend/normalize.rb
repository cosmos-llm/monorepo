# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # The format has no normalizer in this gem.
      class UnsupportedFormat < StandardError
        # @return [Symbol]
        attr_reader :format

        def initialize(format)
          @format = format
          super("no normalizer for stream format #{format.inspect}")
        end
      end

      # Turning each backend's stream into our AgentEvents. Mirrors the Rust
      # +normalize+ module (lib/TODO/-1127).
      #
      # Events are Hashes in the Rust +AgentEvent+ serde shape, the same
      # shape as +Cosmos::Llm::Tool::Loop.run(events:)+ writes. One
      # {Normalizer} per stream format reads {Frame}s and returns events in
      # the order the loop's own events come in:
      #
      # - a turn is one model call and the tools it asked for, from
      #   +turn_started+ to +turn_finished+, where the backend's stream shows
      #   the boundary (Claude Code's messages, OpenCode's steps); otherwise
      #   the backend's whole turn is one;
      # - a tool call is +tool_call_started+, +tool_call_args_delta+s,
      #   +tool_call_ready+ and +tool_started+ (the backend runs it), then
      #   +tool_finished+. Calls carry +origin: {type: backend, id, tool}+
      #   with the backend's own tool name, and their names are mapped by a
      #   {ToolNameMap};
      # - +usage+ comes before the last +turn_finished+.
      #
      # There are no approval events from the CLI formats: a CLI decides,
      # under the posture it was launched with. ACP is the exception: its
      # client ({Acp::Session}) asks our approver and sends
      # +approval_requested+ and +approval_resolved+ between a call's
      # +tool_call_ready+ and +tool_started+.
      module Normalize
        # Formats with a normalizer here. The protocol formats
        # (+acp_json_rpc+, +codex_app_server+, +pi_rpc+) read a recorded
        # server's stdout (one message per frame) for replay; a live run
        # uses their drivers ({Acp::Session}, {CodexApp}, {PiRpc}).
        FORMATS = %i[claude_stream_json codex_json opencode_json gemini_stream_json plain acp_json_rpc
                     codex_app_server pi_rpc].freeze

        module_function

        # The normalizer for a stream format.
        #
        # @param format [Symbol]
        # @param backend [String] the backend's id, for origins and +raw+ events
        # @param tool_names [ToolNameMap]
        # @param emit_raw [Boolean] send frames no other event carries as +raw+
        # @return [Normalizer]
        # @raise [UnsupportedFormat]
        # @example
        #   n = Cosmos::Llm::Backend::Normalize.for_format(:gemini_stream_json, backend: 'gemini')
        #   n.feed(Cosmos::Llm::Backend::Frame.json('type' => 'message', 'role' => 'assistant', 'content' => 'Hi'))
        #   # => [{"type"=>"turn_started", "turn"=>1}, {"type"=>"text_delta", "text"=>"Hi"}]
        def for_format(format, backend:, tool_names: ToolNameMap.builtin, emit_raw: false)
          emitter = Emitter.new(backend: backend, tool_names: tool_names, emit_raw: emit_raw)
          return AcpStream.new(emitter) if format.to_sym == :acp_json_rpc
          return CodexAppStream.new(emitter) if format.to_sym == :codex_app_server
          return PiStream.new(emitter) if format.to_sym == :pi_rpc

          parser = case format.to_sym
                   when :claude_stream_json then ClaudeParser.new
                   when :codex_json then CodexParser.new
                   when :opencode_json then OpenCodeParser.new
                   when :gemini_stream_json then GeminiParser.new
                   when :plain then PlainParser.new
                   else raise UnsupportedFormat, format.to_sym
                   end
          Normalizer.new(parser, emitter)
        end

        # Feeds a whole recorded stream through a normalizer, as a run
        # would. For fixtures and tests.
        #
        # @param format [Symbol]
        # @param stdout [String] the backend's stdout
        # @return [Array<Hash>] the events
        def normalize_all(format, stdout, backend:, tool_names: ToolNameMap.builtin, emit_raw: false)
          n = for_format(format, backend: backend, tool_names: tool_names, emit_raw: emit_raw)
          reader = Reader.for(format)
          out = (reader.push(stdout) + reader.finish).flat_map { |frame| n.feed(frame) }
          out.concat(n.finish) unless n.errored?
          out
        end

        # Reads a non-negative integer field.
        def uint(value, key)
          v = value.is_a?(Hash) ? value[key] : nil
          v.is_a?(Integer) && !v.negative? ? v : 0
        end

        # Reads a string field.
        def str(value, key)
          v = value.is_a?(Hash) ? value[key] : nil
          v.is_a?(String) ? v : nil
        end

        # Reads a number field as a Float.
        def float(value, key)
          v = value.is_a?(Hash) ? value[key] : nil
          v.is_a?(Numeric) ? v.to_f : nil
        end

        # Reads an integer field, negative or not.
        def int(value, key)
          v = value.is_a?(Hash) ? value[key] : nil
          v.is_a?(Integer) ? v : nil
        end

        # JSON with object keys sorted, as serde_json writes a +Value+.
        def json(value) = JSON.generate(sorted(value))

        def sorted(value)
          case value
          when Hash then value.keys.sort.to_h { |k| [k, sorted(value[k])] }
          when Array then value.map { |v| sorted(v) }
          else value
          end
        end

        # Text from a string, a list of +{type: text}+ blocks, or anything
        # else as JSON.
        def text_of(value)
          case value
          when nil then ''
          when String then value
          when Array
            value.map { |c| str(c, 'type') == 'text' && str(c, 'text') ? str(c, 'text') : json(c) }.join("\n")
          else json(value)
          end
        end

        # A message from an error that may be a string or +{message}+.
        def error_message(value, fallback)
          case value
          when String then value.empty? ? fallback : value
          when Hash then str(value, 'message') || str(value['data'], 'message') || json(value)
          else fallback
          end
        end

        # A successful text outcome, in the Rust +ToolOutcome+ shape.
        def outcome(text, is_error: false, display: nil)
          hash = { 'content' => [{ 'type' => 'text', 'text' => text.to_s }], 'is_error' => is_error }
          hash['display'] = display if display
          hash
        end
      end

      # Frames for the JSON formats; whole untrimmed lines for plain text.
      # @api private
      class Reader
        def self.for(format) = format.to_sym == :plain ? PlainLines.new : JsonLines.new
      end

      # Plain-text lines, newline included and nothing trimmed.
      # @api private
      class PlainLines
        def initialize
          @partial = String.new(encoding: Encoding::BINARY)
        end

        def push(bytes)
          @partial << bytes.b
          out = []
          while (pos = @partial.index("\n"))
            out << Frame.text(Probe.lossy(@partial.slice!(0, pos + 1)))
          end
          out
        end

        def finish
          return [] if @partial.empty?

          rest = @partial
          @partial = String.new(encoding: Encoding::BINARY)
          [Frame.text(Probe.lossy(rest))]
        end
      end

      # Reads one backend's frames and returns our events. Mirrors the Rust
      # +Normalizer+ trait.
      class Normalizer
        def initialize(parser, emitter)
          @parser = parser
          @out = emitter
        end

        # Handles one frame.
        #
        # @param frame [Frame]
        # @return [Array<Hash>]
        def feed(frame)
          @parser.frame(@out, frame)
          @out.take
        end

        # The stream ended: closes an open turn.
        #
        # @return [Array<Hash>]
        def finish
          @out.close_turn('end_turn')
          @out.take
        end

        # The run was interrupted: ends an open turn as +interrupted+.
        #
        # @return [Array<Hash>]
        def interrupt
          @out.interrupt
          @out.take
        end

        # @return [String, nil] the backend's own session id, once it has said it
        def session_id = @out.session_id

        # Whether the backend said its turn is over (a result frame or equivalent).
        def ended? = @out.ended

        # Whether an +error+ event was sent.
        def errored? = @out.errored

        # Whether the stream carried the backend's structured sign that the
        # turn ended before any model call (for Claude Code, an error
        # +result+ with no turns and no API time). For a turn that tried to
        # resume, that means the stored session was rejected; for any other
        # turn it means nothing. See {ResumeFailure}.
        def resume_rejected? = @out.resume_rejected
      end

      # Shared event bookkeeping: turns, tool-call order, usage totals.
      # Every parser writes through it, so the order rules hold for all of
      # them.
      # @api private
      class Emitter
        Call = Struct.new(:started, :ready, :running, :finished, :scanner)

        USAGE_KEYS = %w[prompt_tokens completion_tokens total_tokens cache_read_tokens cache_write_tokens
                        reasoning_tokens steps].freeze

        attr_accessor :session_id, :ended, :resume_rejected
        attr_reader :errored, :backend

        def initialize(backend:, tool_names:, emit_raw:)
          @backend = backend.to_s
          @tool_names = tool_names
          @emit_raw = emit_raw
          @events = []
          @turn = 0
          @open = false
          @pending_end = nil
          @calls = Hash.new { |h, k| h[k] = Call.new(false, false, false, false, nil) }
          @total = nil
          @session_id = nil
          @ended = false
          @errored = false
          @resume_rejected = false
        end

        def take
          events = @events
          @events = []
          events
        end

        def push(event) = @events << event

        def open? = @open

        # Starts a new turn, closing the previous one first.
        def begin_turn
          flush_pending
          push('type' => 'turn_finished', 'turn' => @turn, 'stop' => { 'type' => 'tool_use' }) if @open
          @turn += 1
          @open = true
          push('type' => 'turn_started', 'turn' => @turn)
        end

        def ensure_turn = (begin_turn unless @open)

        # The backend said the turn ended. The +turn_finished+ waits for the
        # next turn or the end of the run, so tool results and the run's
        # usage that arrive after the model stopped still come before it.
        def end_turn(stop)
          return unless @open

          @open = false
          @pending_end = stop
        end

        # Sends the held end, or ends an open turn with +stop+.
        def close_turn(stop)
          if @pending_end
            flush_pending
          elsif @open
            @open = false
            push('type' => 'turn_finished', 'turn' => @turn, 'stop' => { 'type' => stop })
          end
        end

        def interrupt
          return unless @open || @pending_end

          @open = false
          @pending_end = nil
          push('type' => 'turn_finished', 'turn' => @turn, 'stop' => { 'type' => 'interrupted' })
        end

        def text(text)
          return if text.nil? || text.empty?

          ensure_turn
          push('type' => 'text_delta', 'text' => text)
        end

        def thinking(text)
          return if text.nil? || text.empty?

          ensure_turn
          push('type' => 'thinking_delta', 'text' => text)
        end

        def thinking_tokens(tokens)
          ensure_turn
          push('type' => 'thinking_tokens', 'tokens' => tokens)
        end

        # The model began a call; its arguments will stream.
        def tool_started(id, raw)
          ensure_turn
          return if @calls.key?(id) && @calls[id].started

          name = name(raw)
          call = @calls[id]
          call.started = true
          call.scanner = PartialArgsFieldExtractor.for_write_tool(raw) || PartialArgsFieldExtractor.for_write_tool(name)
          push('type' => 'tool_call_started', 'call_id' => id, 'name' => name, 'origin' => origin(raw))
        end

        def tool_args_delta(id, delta)
          scanner = @calls.key?(id) ? @calls[id].scanner : nil
          hit = scanner&.push(delta)&.first
          push('type' => 'tool_call_args_delta', 'call_id' => id, 'delta' => delta)
          push('type' => 'tool_call_target', 'call_id' => id, 'path' => hit.value) if hit
        end

        # The backend is running a call whose arguments are not known yet.
        def tool_in_flight(id, raw)
          ensure_turn
          call = @calls[id]
          return if call.running

          call.running = true
          call.started = true
          push('type' => 'tool_in_flight', 'call_id' => id, 'name' => name(raw), 'origin' => origin(raw))
        end

        # The call's arguments are known, and the backend runs it.
        def tool_ready(id, raw, input)
          tool_started(id, raw)
          call = @calls[id]
          return if call.ready

          call.ready = true
          in_flight = call.running
          call.running = true
          push('type' => 'tool_call_ready', 'call_id' => id, 'name' => name(raw), 'input' => input,
               'origin' => origin(raw))
          push('type' => 'tool_started', 'call_id' => id) unless in_flight
        end

        # The call's arguments are known, but it waits (for approval) before
        # the backend runs it: no +tool_started+ yet.
        def tool_ready_waiting(id, raw, input)
          tool_started(id, raw)
          call = @calls[id]
          return if call.ready

          call.ready = true
          push('type' => 'tool_call_ready', 'call_id' => id, 'name' => name(raw), 'input' => input,
               'origin' => origin(raw))
        end

        # The backend began running a call: +tool_started+ once its
        # arguments are known, +tool_in_flight+ before.
        def tool_running(id, raw)
          return tool_in_flight(id, raw) unless @calls.key?(id) && @calls[id].ready

          call = @calls[id]
          return if call.running

          call.running = true
          push('type' => 'tool_started', 'call_id' => id)
        end

        # @return [Array(Boolean, Boolean), nil] +[ready, finished]+ for a
        #   call that was started
        def call_state(id)
          call = @calls.key?(id) ? @calls[id] : nil
          call&.started ? [call.ready, call.finished] : nil
        end

        def tool_finished(id, result)
          call = @calls[id]
          return if call.finished

          call.finished = true
          push('type' => 'tool_finished', 'call_id' => id, 'result' => result)
        end

        # One model call's usage (a Hash of the +TokenUsage+ counters, with
        # an optional +cost+), sent with the run's running total.
        def usage(turn)
          turn = USAGE_KEYS.to_h { |k| [k, turn.fetch(k, 0)] }.merge(turn.slice('cost'))
          turn['total_tokens'] = turn['prompt_tokens'] + turn['completion_tokens'] if turn['total_tokens'].zero?
          turn['cost_status'] = { 'type' => 'available' } if turn['cost']
          @total = add(@total, turn)
          push('type' => 'usage', 'turn' => turn, 'total' => @total.dup)
        end

        def error(message, retryable: false)
          @errored = true
          push('type' => 'error', 'message' => message, 'retryable' => retryable)
        end

        def raw(value)
          push('type' => 'raw', 'source' => @backend, 'value' => value) if @emit_raw
        end

        def raw_frame(frame) = raw(frame.value)

        # The +origin+ of a call the backend named +raw+.
        def origin(raw) = { 'type' => 'backend', 'id' => @backend, 'tool' => raw }

        # Our name for the backend's tool +raw+.
        def name(raw) = @tool_names.canonical(raw)

        private

        def flush_pending
          return unless @pending_end

          push('type' => 'turn_finished', 'turn' => @turn, 'stop' => { 'type' => @pending_end })
          @pending_end = nil
        end

        # The Rust +TokenUsage::add+: counters sum; cost sums only when the
        # turn reported one; the cost status is the first one seen (the
        # normalizers only ever report +available+).
        def add(total, turn)
          return turn.dup if total.nil?

          sum = USAGE_KEYS.to_h { |k| [k, total[k] + turn[k]] }
          cost = turn['cost'] ? (total['cost'] || 0.0) + turn['cost'] : total['cost']
          sum['cost'] = cost if cost
          status = total['cost_status'] || turn['cost_status']
          sum['cost_status'] = status if status
          sum
        end
      end
    end
  end
end
