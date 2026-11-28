# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # ACP +session/update+ notifications to our events. Mirrors the Rust
      # +normalize::acp::AcpStream+.
      #
      # It is driven two ways: by the live client ({Acp::Session}), which
      # calls its methods as messages arrive and adds the approval events,
      # and as a normalizer over a recorded agent's stdout, one JSON-RPC
      # message per frame ({Normalize.for_format}).
      #
      # A whole +session/prompt+ is one turn. Tool calls follow the loop's
      # order: +tool_call_started+, +tool_call_ready+ once +rawInput+ is
      # known, the approval events when the agent asks, +tool_started+ when
      # its status turns +in_progress+ (or +tool_in_flight+ if the input is
      # still unknown), and +tool_finished+ when it is +completed+ or
      # +failed+. A call the agent never closes is closed when the turn
      # ends, with an error outcome whose +display+ says +host_synthesized+.
      class AcpStream
        N = Normalize

        # Kinds that only read.
        READ_ONLY_KINDS = %w[read search think fetch].freeze
        # Kinds that can destroy or overwrite data.
        DESTRUCTIVE_KINDS = %w[edit delete move execute].freeze
        # What an interrupted call's synthesized result says, as the Rust
        # +ToolOutcome::interrupted+.
        INTERRUPTED_TEXT = 'Interrupted by user'

        # What is known about one tool call, merged across updates.
        # @api private
        Call = Struct.new(:kind, :title, :status, :input, :content, :raw_output, :locations, :denied)

        # @param emitter [Emitter]
        def initialize(emitter)
          @out = emitter
          @calls = {}
          @order = []
          @unnamed = 0
        end

        # @return [Array<Hash>] the events produced since the last call
        def take = @out.take

        # @return [String]
        def backend = @out.backend

        # @param id [String]
        def session_id=(id)
          @out.session_id = id
        end

        # @return [String, nil]
        def session_id = @out.session_id

        # Whether the prompt returned.
        def ended? = @out.ended

        # Whether an +error+ event was sent.
        def errored? = @out.errored

        # ACP has no structured resume rejection on the stream: the client
        # sees it as a +session/load+ error.
        def resume_rejected? = false

        # The prompt was sent: the turn starts.
        def begin_prompt = @out.begin_turn

        # One +session/update+ payload (the +update+ object).
        #
        # @param update [Hash]
        def update(update)
          case N.str(update, 'sessionUpdate')
          when 'agent_message_chunk' then chunk(update) { |t| @out.text(t) }
          when 'agent_thought_chunk' then chunk(update) { |t| @out.thinking(t) }
          when 'tool_call', 'tool_call_update' then @out.raw(update) unless merge(update)
          else @out.raw(update)
          end
        end

        # A +session/request_permission+'s +toolCall+: merges it, sends the
        # call's events, and builds the request for our approver.
        #
        # @param tool_call [Hash]
        # @return [Cosmos::Llm::ApprovalRequest]
        def permission(tool_call)
          id = merge(tool_call) || unnamed_call(tool_call)
          call = @calls.fetch(id)
          ready(id, call)

          preview = {}
          preview['title'] = call.title if call.title
          preview['kind'] = call.kind
          preview['locations'] = call.locations if call.locations
          preview['content'] = call.content if call.content
          hints = Cosmos::Llm::ToolHints.new(read_only: READ_ONLY_KINDS.include?(call.kind),
                                             destructive: DESTRUCTIVE_KINDS.include?(call.kind),
                                             paths: location_paths(call.locations))
          Cosmos::Llm::ApprovalRequest.new(call_id: id, tool: @out.name(call.kind), input: call.input || {},
                                           preview: preview, hints: hints, origin: @out.origin(call.kind))
        end

        # @param request [Cosmos::Llm::ApprovalRequest]
        def approval_requested(request)
          @out.push('type' => 'approval_requested', 'request' => request.to_h)
        end

        # @param call_id [String]
        # @param decision [Cosmos::Llm::Decision]
        def approval_resolved(call_id, decision)
          @out.push('type' => 'approval_resolved', 'call_id' => call_id, 'decision' => decision.to_h)
        end

        # Our approver denied the call; +result+ is what a synthesized close
        # reports if the agent never closes it.
        def denied(call_id, result)
          @calls[call_id]&.denied = result
        end

        # The +session/prompt+ result: closes open rows, sends usage, ends
        # the turn. +stop+ (a stop type String) overrides the agent's
        # +stopReason+.
        #
        # @param result [Hash]
        # @param stop [String, nil]
        def prompt_finished(result, stop = nil)
          stop ||= stop_of(N.str(result, 'stopReason'))
          close_rows(stop == 'interrupted' ? :interrupted : :unreported)
          @out.usage(usage_of(result['usage'])) if result.is_a?(Hash) && result['usage'].is_a?(Hash)
          @out.ensure_turn
          @out.close_turn(stop)
          @out.ended = true
        end

        # The run was interrupted: closes rows and ends the turn.
        def interrupt_rows
          close_rows(:interrupted)
          @out.interrupt
        end

        # The run failed: closes rows and sends an +error+.
        def fail(message, retryable)
          close_rows(:unreported)
          @out.error(message, retryable: retryable)
        end

        # @param value [Object]
        def raw(value) = @out.raw(value)

        # Closes every call that was shown and has no result: +:unreported+
        # when the turn ended without one, +:interrupted+ when the run was.
        def close_rows(how)
          @order.each do |id|
            state = @out.call_state(id)
            next if state.nil? || state[1]

            call = @calls.fetch(id)
            ready(id, call)
            text, reason = if call.denied then [call.denied, 'denied']
                           elsif how == :interrupted then [INTERRUPTED_TEXT, 'interrupted']
                           else ["#{backend} never reported a result for this call", 'unreported']
                           end
            @out.tool_finished(id, N.outcome(text, is_error: true,
                                                   display: { 'host_synthesized' => true, 'reason' => reason }))
          end
        end

        # -- the normalizer interface, for a recorded stream

        # @param frame [Frame]
        # @return [Array<Hash>]
        def feed(frame)
          frame.json? ? message(frame.value) : @out.raw_frame(frame)
          @out.take
        end

        # @return [Array<Hash>]
        def finish
          close_rows(:unreported)
          @out.close_turn('end_turn')
          @out.take
        end

        # @return [Array<Hash>]
        def interrupt
          interrupt_rows
          @out.take
        end

        private

        def message(v)
          return @out.raw(v) unless v.is_a?(Hash)

          case N.str(v, 'method')
          when 'session/update'
            u = v['params'].is_a?(Hash) ? v['params']['update'] : nil
            u ? update(u) : @out.raw(v)
          when 'session/request_permission'
            tc = v['params'].is_a?(Hash) ? v['params']['toolCall'] : nil
            merge(tc) if tc
            @out.raw(v)
          when nil then response(v)
          else @out.raw(v)
          end
        end

        def response(v)
          r = v['result']
          if r.is_a?(Hash) && r.key?('stopReason')
            prompt_finished(r)
          else
            # Error responses may be expected (an unsupported method the
            # client falls back from), so a replay cannot tell a failure
            # from one.
            id = N.str(r, 'sessionId')
            self.session_id = id if id
            @out.raw(v)
          end
        end

        def chunk(update)
          text = block_text(update['content'])
          text ? yield(text) : @out.raw(update)
        end

        def unnamed_call(tool_call)
          @unnamed += 1
          id = "acp-permission-#{@unnamed}"
          merge((tool_call.is_a?(Hash) ? tool_call : {}).merge('toolCallId' => id))
          id
        end

        # Merges a +tool_call+ or +tool_call_update+ and sends what changed.
        # Returns the call's id.
        def merge(u)
          id = N.str(u, 'toolCallId')
          return nil unless id

          unless @calls.key?(id)
            @order << id
            @calls[id] = Call.new('')
          end
          call = @calls[id]
          call.kind = N.str(u, 'kind') || 'other' if call.kind.empty?
          call.title = N.str(u, 'title') if N.str(u, 'title')
          call.status = N.str(u, 'status') if N.str(u, 'status')
          { 'rawInput' => :input=, 'content' => :content=, 'rawOutput' => :raw_output=,
            'locations' => :locations= }.each { |key, set| call.public_send(set, u[key]) unless u[key].nil? }
          sync(id, call)
          id
        end

        def sync(id, call)
          kind = call.kind
          @out.tool_started(id, kind)
          @out.tool_ready_waiting(id, kind, call.input) if call.input
          case call.status
          when 'in_progress' then @out.tool_running(id, kind)
          when 'completed', 'failed'
            ready(id, call)
            @out.tool_running(id, kind) unless call.denied
            @out.tool_finished(id, outcome(call))
          end
        end

        # Sends +tool_call_ready+ with whatever input is known.
        def ready(id, call) = @out.tool_ready_waiting(id, call.kind, call.input || {})

        def block_text(block)
          N.str(block, 'type') == 'text' ? N.str(block, 'text') : nil
        end

        def location_paths(locations)
          locations.is_a?(Array) ? locations.filter_map { |l| N.str(l, 'path') } : []
        end

        # An ACP +stopReason+ as ours. +max_tokens+ and +refusal+ end the
        # turn like +end_turn+.
        def stop_of(reason)
          case reason
          when 'cancelled' then 'interrupted'
          when 'max_turn_requests' then 'steps'
          else 'end_turn'
          end
        end

        # ACP's (unstable) prompt-response +usage+.
        def usage_of(u)
          { 'prompt_tokens' => N.uint(u, 'inputTokens'), 'completion_tokens' => N.uint(u, 'outputTokens'),
            'total_tokens' => N.uint(u, 'totalTokens'), 'cache_read_tokens' => N.uint(u, 'cachedReadTokens'),
            'cache_write_tokens' => N.uint(u, 'cachedWriteTokens'), 'reasoning_tokens' => N.uint(u, 'thoughtTokens'),
            'steps' => 1 }
        end

        # A finished call's result.
        def outcome(call)
          text = content_text(call.content)
          text = N.text_of(call.raw_output) if text.empty? && call.raw_output
          failed = call.status == 'failed'
          text = call.denied if failed && text.empty? && call.denied

          display = {}
          display['title'] = call.title if call.title
          display['kind'] = call.kind
          display['content'] = call.content if call.content
          display['raw_output'] = call.raw_output if call.raw_output
          display['locations'] = call.locations if call.locations
          N.outcome(text, is_error: failed, display: display)
        end

        def content_text(content)
          return '' unless content.is_a?(Array)

          content.map do |item|
            case N.str(item, 'type')
            when 'content'
              b = item['content']
              b.nil? ? nil : block_text(b) || N.json(b)
            when 'diff' then "diff #{N.str(item, 'path') || '?'}"
            when 'terminal' then "terminal #{N.str(item, 'terminalId') || '?'}"
            else N.json(item)
            end
          end.compact.join("\n")
        end
      end
    end
  end
end
