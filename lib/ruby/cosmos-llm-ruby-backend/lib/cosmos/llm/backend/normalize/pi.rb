# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # +pi --mode rpc+ events to ours. Mirrors the Rust
      # +normalize::pi::PiStream+.
      #
      # Driven by the live driver ({PiRpc::Session}) and, as a normalizer,
      # over a recorded session's stdout.
      #
      # pi's +turn_start+ ... +turn_end+ is one turn (a model call and the
      # tools it asked for); +turn_end+ carries the assistant message's
      # +usage+ and +stopReason+. Tool calls stream as +message_update+
      # events (+toolcall_start+, +toolcall_delta+, +toolcall_end+) and run
      # as +tool_execution_start+ ... +tool_execution_end+. The run is over at
      # +agent_end+ (unless it says +willRetry+) or +agent_settled+, never at
      # the +success: true+ that only says a prompt was accepted.
      class PiStream
        N = Normalize

        # @param emitter [Emitter]
        def initialize(emitter)
          @out = emitter
          @streaming_calls = {}
          @order = []
          @streamed = false
          @interrupted = false
          @pending_error = nil
        end

        def take = @out.take
        def backend = @out.backend
        def session_id = @out.session_id
        def ended? = @out.ended
        def errored? = @out.errored
        def resume_rejected? = false
        def raw(value) = @out.raw(value)

        def session_id=(id)
          @out.session_id = id
        end

        # The host is cancelling: the turns that end now end interrupted.
        def cancelling
          @interrupted = true
        end

        # pi ran the prompt as one of its own commands: nothing follows.
        def handled
          @out.ended = true
        end

        # pi's usage as our +TokenUsage+ counters.
        def self.usage_of(u)
          usage = { 'prompt_tokens' => N.uint(u, 'input'), 'completion_tokens' => N.uint(u, 'output'),
                    'total_tokens' => N.uint(u, 'totalTokens'), 'cache_read_tokens' => N.uint(u, 'cacheRead'),
                    'cache_write_tokens' => N.uint(u, 'cacheWrite'), 'reasoning_tokens' => N.uint(u, 'reasoning'),
                    'steps' => 1 }
          cost = N.float(u['cost'], 'total')
          usage['cost'] = cost if cost
          usage
        end

        # One event (a line with no +id+).
        #
        # @param v [Hash]
        def event(v)
          case N.str(v, 'type')
          when 'turn_start'
            @streamed = false
            @out.begin_turn
          when 'message_start' then @streamed = false if N.str(v['message'], 'role') == 'assistant'
          when 'message_update'
            v['assistantMessageEvent'].is_a?(Hash) ? update(v['assistantMessageEvent']) : @out.raw(v)
          when 'message_end' then message_end(v['message'])
          when 'tool_execution_start' then execution_start(v)
          when 'tool_execution_end' then execution_end(v)
          when 'turn_end' then turn_end(v['message'].is_a?(Hash) ? v['message'] : {})
          when 'agent_end'
            if v['willRetry'] == true
              @pending_error = nil
              @out.raw(v)
            else
              settle
            end
          when 'agent_settled' then settle unless @out.ended
          when 'auto_retry_end'
            if v['success'] == false && !@out.errored
              @out.error(N.str(v, 'finalError') || 'pi gave up retrying', retryable: true)
            else
              @out.raw(v)
            end
          else @out.raw(v)
          end
        end

        # The run was interrupted: closes rows and ends the turn.
        def interrupt_rows
          @interrupted = true
          close_rows
          @out.interrupt
        end

        # The run failed: closes rows and sends an +error+ unless one was sent.
        def fail(message, retryable)
          close_rows
          @out.error(message, retryable: retryable) unless @out.errored
        end

        # -- the normalizer interface, for a recorded stream

        def feed(frame)
          if !frame.json?
            @out.raw_frame(frame)
          elsif N.str(frame.value, 'type') == 'response'
            data = frame.value['data']
            id = N.str(data, 'sessionFile') || N.str(data, 'sessionId')
            self.session_id = id if id
            @out.raw(frame.value)
          else
            event(frame.value)
          end
          @out.take
        end

        def finish
          close_rows
          @out.close_turn('end_turn')
          @out.take
        end

        def interrupt
          interrupt_rows
          @out.take
        end

        private

        def shown(id) = (@order << id unless @order.include?(id))

        def message_end(message)
          return unless message.is_a?(Hash) && N.str(message, 'role') == 'assistant' && !@streamed

          # A message that never streamed: send it whole.
          Array(message['content']).each do |block|
            case N.str(block, 'type')
            when 'text' then @out.text(N.str(block, 'text') || '')
            when 'thinking' then @out.thinking(N.str(block, 'thinking') || '')
            end
          end
        end

        def execution_start(v)
          id = N.str(v, 'toolCallId') || ''
          name = N.str(v, 'toolName') || 'tool'
          shown(id)
          if @out.call_state(id)&.first
            @out.tool_running(id, name)
          else
            @out.tool_ready(id, name, v['args'] || {})
          end
        end

        def execution_end(v)
          id = N.str(v, 'toolCallId') || ''
          result = v['result']
          content = result.is_a?(Hash) && result.key?('content') ? result['content'] : result
          @out.tool_finished(id, N.outcome(N.text_of(content), is_error: v['isError'] == true))
        end

        def turn_end(message)
          if message['usage'].is_a?(Hash)
            @out.ensure_turn
            @out.usage(self.class.usage_of(message['usage']))
          end
          reason = N.str(message, 'stopReason')
          # pi may retry it (+agent_end+ says +willRetry+).
          @pending_error = N.str(message, 'errorMessage') || 'pi turn failed' if reason == 'error'
          @out.end_turn(@interrupted ? 'interrupted' : stop_of(reason))
        end

        def stop_of(reason)
          case reason
          when 'toolUse' then 'tool_use'
          when 'aborted' then 'interrupted'
          else 'end_turn'
          end
        end

        def update(e)
          index = N.uint(e, 'contentIndex')
          case N.str(e, 'type')
          when 'text_delta'
            @streamed = true
            @out.text(N.str(e, 'delta') || '')
          when 'thinking_delta'
            @streamed = true
            @out.thinking(N.str(e, 'delta') || '')
          when 'toolcall_start' then toolcall_start(e, index)
          when 'toolcall_delta'
            id = @streaming_calls[index]
            @out.tool_args_delta(id, N.str(e, 'delta') || '') if id
          when 'toolcall_end' then toolcall_end(e, index)
          when 'error'
            unless @out.errored
              message = N.str(e, 'error') || N.str(e, 'reason') || 'pi stream failed'
              @out.error(message, retryable: Driver.transient?(message))
            end
          else @out.raw({ 'type' => 'message_update', 'assistantMessageEvent' => e })
          end
        end

        def toolcall_start(e, index)
          call = e['toolCall']
          id = N.str(e, 'id') || N.str(call, 'id') || ''
          name = N.str(e, 'toolName') || N.str(call, 'name') || 'tool'
          return if id.empty?

          shown(id)
          @out.tool_started(id, name)
          @streaming_calls[index] = id
        end

        def toolcall_end(e, index)
          call = e['toolCall']
          return unless call.is_a?(Hash)

          id = N.str(call, 'id') || ''
          @streaming_calls.delete(index)
          shown(id)
          @out.tool_ready_waiting(id, N.str(call, 'name') || 'tool', call['arguments'] || {})
        end

        def settle
          close_rows
          if (message = @pending_error)
            @pending_error = nil
            @out.error(message, retryable: Driver.transient?(message)) unless @out.errored
          end
          @out.close_turn(@interrupted ? 'interrupted' : 'end_turn')
          @out.ended = true
        end

        def close_rows
          @order.each do |id|
            state = @out.call_state(id)
            next if state.nil? || state[1]

            text, reason = if @interrupted then [AcpStream::INTERRUPTED_TEXT, 'interrupted']
                           else ["#{backend} never reported a result for this call", 'unreported']
                           end
            @out.tool_finished(id, N.outcome(text, is_error: true,
                                                   display: { 'host_synthesized' => true, 'reason' => reason }))
          end
        end
      end
    end
  end
end
