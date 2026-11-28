# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # +codex app-server+ notifications to our events. Mirrors the Rust
      # +normalize::codex_app::CodexAppStream+.
      #
      # It is driven by the live driver ({CodexApp::Session}), which adds the
      # approval events, and as a normalizer over a recorded server's stdout,
      # one JSON-RPC message per frame.
      #
      # One Codex turn (+turn/started+ ... +turn/completed+) is one turn.
      # Items map as in +codex exec --json+, with camelCase types:
      # +commandExecution+ (with +item/commandExecution/outputDelta+ as
      # +tool_output_delta+), +fileChange+ (one row per changed file,
      # +<item>#<n>+, announced early by +item/fileChange/patchUpdated+ on
      # servers that send it), +mcpToolCall+, +webSearch+. Text and
      # reasoning stream from +item/agentMessage/delta+ and
      # +item/reasoning/*Delta+; an item that never streamed is sent whole
      # when it completes. Usage is the change in
      # +thread/tokenUsage/updated+'s thread total over the turn.
      class CodexAppStream
        N = Normalize
        COMMAND = 'command_execution'
        FILE_CHANGE = 'file_change'
        WEB_SEARCH = 'web_search'
        USAGE_FIELDS = { 'prompt_tokens' => 'inputTokens', 'completion_tokens' => 'outputTokens',
                         'total_tokens' => 'totalTokens', 'cache_read_tokens' => 'cachedInputTokens',
                         'cache_write_tokens' => 'cacheWriteInputTokens',
                         'reasoning_tokens' => 'reasoningOutputTokens' }.freeze

        attr_accessor :turn_id

        # @param emitter [Emitter]
        def initialize(emitter)
          @out = emitter
          @streamed = {}
          @last_message = nil
          @order = []
          @denied = {}
          @total = zero
          @base = zero
          @turn_id = nil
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

        # A thread's usage counters as our +TokenUsage+ counters.
        def self.usage_of(u) = USAGE_FIELDS.to_h { |ours, theirs| [ours, N.uint(u, theirs)] }

        # One server notification.
        #
        # @param method [String]
        # @param params [Hash, nil]
        def notification(method, params)
          params = {} unless params.is_a?(Hash)
          item_id = N.str(params, 'itemId') || ''
          case method
          when 'thread/started'
            id = N.str(params['thread'], 'id')
            self.session_id = id if id
          when 'turn/started'
            id = N.str(params['turn'], 'id')
            @turn_id = id if id
            begin_turn
          when 'item/started' then item_started(params['item']) if params['item'].is_a?(Hash)
          when 'item/completed' then item_completed(params['item']) if params['item'].is_a?(Hash)
          when 'item/agentMessage/delta'
            @streamed[item_id] = true
            message_text(item_id, N.str(params, 'delta') || '')
          when 'item/reasoning/summaryTextDelta', 'item/reasoning/textDelta'
            @streamed[item_id] = true
            @out.thinking(N.str(params, 'delta') || '')
          when 'item/commandExecution/outputDelta'
            delta = N.str(params, 'delta') || ''
            @out.push('type' => 'tool_output_delta', 'call_id' => item_id, 'chunk' => delta) unless delta.empty?
          when 'item/fileChange/patchUpdated'
            changes('id' => item_id, 'changes' => params['changes']).each do |cid, input|
              announce(cid, FILE_CHANGE, input)
            end
          when 'thread/tokenUsage/updated'
            total = params['tokenUsage'].is_a?(Hash) ? params['tokenUsage']['total'] : nil
            @total = self.class.usage_of(total) if total.is_a?(Hash)
          when 'turn/completed' then turn_completed(params['turn'].is_a?(Hash) ? params['turn'] : {})
          when 'error' then error_note(method, params)
          else @out.raw({ 'method' => method, 'params' => params })
          end
        end

        # The turn started: usage is counted from here.
        def begin_turn
          @base = @total
          @last_message = nil
          @out.begin_turn
        end

        # The approval request for a server's +requestApproval+, announcing
        # its row first.
        #
        # @return [Cosmos::Llm::ApprovalRequest]
        def approval(method, params)
          params = {} unless params.is_a?(Hash)
          id = N.str(params, 'itemId') || N.str(params, 'approvalId') || 'codex-approval'
          reason = N.str(params, 'reason')
          if method.include?('fileChange')
            raw = FILE_CHANGE
            input = {}
            root = N.str(params, 'grantRoot')
            input['grant_root'] = root if root
          else
            raw = COMMAND
            input = { 'command' => N.text_of(params['command']) }
            cwd = N.str(params, 'cwd')
            input['cwd'] = cwd if cwd
          end
          announce(id, raw, input) if @out.call_state(id).nil?
          Cosmos::Llm::ApprovalRequest.new(call_id: id, tool: @out.name(raw), input: input,
                                           preview: reason && { 'reason' => reason },
                                           hints: Cosmos::Llm::ToolHints.new(destructive: true),
                                           origin: @out.origin(raw))
        end

        def approval_requested(request)
          @out.push('type' => 'approval_requested', 'request' => request.to_h)
        end

        def approval_resolved(call_id, decision)
          @denied[call_id] = Driver.denial_text(decision.reason) if decision.type == :deny
          @out.push('type' => 'approval_resolved', 'call_id' => call_id, 'decision' => decision.to_h)
        end

        # The run was interrupted: closes rows and ends the turn.
        def interrupt_rows
          close_rows(true)
          @out.interrupt
        end

        # The run failed: closes rows and sends an +error+ unless one was sent.
        def fail(message, retryable)
          close_rows(false)
          @out.error(message, retryable: retryable) unless @out.errored
        end

        # -- the normalizer interface, for a recorded stream

        def feed(frame)
          if frame.json?
            kind, *rest = JsonRpc.parse(frame.value)
            case kind
            when :notification then notification(*rest)
            when :response
              id = rest[1].is_a?(Hash) ? N.str(rest[1]['thread'], 'id') : nil
              self.session_id = id if id && rest[2].nil?
              @out.raw(frame.value)
            else @out.raw(frame.value)
            end
          else
            @out.raw_frame(frame)
          end
          @out.take
        end

        def finish
          close_rows(false)
          @out.close_turn('end_turn')
          @out.take
        end

        def interrupt
          interrupt_rows
          @out.take
        end

        private

        def zero = USAGE_FIELDS.keys.to_h { |k| [k, 0] }

        def error_note(method, params)
          if params['willRetry'] == true
            @out.raw({ 'method' => method, 'params' => params })
          elsif !@out.errored
            message = N.error_message(params['error'], 'Codex turn failed')
            @out.error(message, retryable: Driver.transient?(message))
          end
        end

        def changes(item)
          id = N.str(item, 'id') || ''
          list = item['changes'].is_a?(Array) ? item['changes'] : []
          list.each_with_index.map { |c, i| ["#{id}##{i}", change_input(c)] }
        end

        # +kind+ is +{"type": "add"}+ here, a plain string in +exec --json+.
        def change_input(c)
          kind = case (k = c.is_a?(Hash) ? c['kind'] : nil)
                 when String then k
                 when nil then 'update'
                 else N.str(k, 'type') || 'update'
                 end
          { 'path' => N.str(c, 'path') || '', 'kind' => kind }
        end

        def mcp_name(item) = "mcp__#{N.str(item, 'server') || 'unknown'}__#{N.str(item, 'tool') || 'unknown'}"

        def shown(id) = (@order << id unless @order.include?(id))

        def begin_call(id, raw, input)
          shown(id)
          if @out.call_state(id)&.first
            @out.tool_running(id, raw)
          else
            @out.tool_ready(id, raw, input)
          end
        end

        def announce(id, raw, input)
          shown(id)
          @out.tool_ready_waiting(id, raw, input)
        end

        def declined(id, fallback)
          text = @denied[id] || (fallback.empty? ? 'declined' : fallback)
          N.outcome(text, is_error: true, display: { 'status' => 'declined' })
        end

        def message_text(id, text)
          return if text.empty?

          @out.text("\n") if @last_message && @last_message[0] != id && !@last_message[1] && !text.start_with?("\n")
          @out.text(text)
          @last_message = [id, text.end_with?("\n")]
        end

        def item_started(item)
          id = N.str(item, 'id') || ''
          case N.str(item, 'type')
          when 'commandExecution' then begin_call(id, COMMAND, { 'command' => N.text_of(item['command']) })
          when 'fileChange'
            changes(item).each { |cid, input| begin_call(cid, FILE_CHANGE, input) }
            # An approval was asked for the whole item.
            @out.tool_running(id, FILE_CHANGE) if @out.call_state(id)
          when 'mcpToolCall' then begin_call(id, mcp_name(item), item['arguments'] || {})
          when 'webSearch'
            shown(id)
            @out.tool_in_flight(id, WEB_SEARCH)
          end
        end

        def item_completed(item)
          id = N.str(item, 'id') || ''
          status = N.str(item, 'status') || 'completed'
          case N.str(item, 'type')
          when 'agentMessage' then message_text(id, N.str(item, 'text') || '') unless @streamed[id]
          when 'reasoning' then reasoning_completed(id, item)
          when 'commandExecution' then command_completed(id, item, status)
          when 'fileChange' then file_change_completed(id, item, status)
          when 'mcpToolCall' then mcp_completed(id, item, status)
          when 'webSearch'
            shown(id)
            @out.tool_in_flight(id, WEB_SEARCH)
            query = N.str(item, 'query') || N.str(item['action'], 'query') || ''
            @out.tool_ready(id, WEB_SEARCH, { 'query' => query })
            @out.tool_finished(id, N.outcome(''))
          when 'userMessage' then nil
          else @out.raw({ 'method' => 'item/completed', 'params' => { 'item' => item } })
          end
        end

        def reasoning_completed(id, item)
          return if @streamed[id]

          parts = ->(k) { item[k].is_a?(Array) ? item[k].grep(String) : [] }
          text = parts.call('summary')
          text = parts.call('content') if text.empty?
          @out.thinking(text.join("\n\n"))
        end

        def command_completed(id, item, status)
          input = { 'command' => N.text_of(item['command']) }
          if status == 'declined'
            announce(id, COMMAND, input)
            return @out.tool_finished(id, declined(id, ''))
          end
          begin_call(id, COMMAND, input)
          output = N.text_of(item['aggregatedOutput'])
          code = N.int(item, 'exitCode')
          @out.tool_finished(id,
                             N.outcome(output, is_error: status == 'failed', display: code && { 'exit_code' => code }))
        end

        def file_change_completed(id, item, status)
          summaries = changes(item).map do |cid, input|
            summary = "#{input['kind']} #{input['path']}"
            result = case status
                     when 'declined'
                       announce(cid, FILE_CHANGE, input)
                       declined(id, summary)
                     else
                       begin_call(cid, FILE_CHANGE, input)
                       N.outcome(summary, is_error: status == 'failed')
                     end
            @out.tool_finished(cid, result)
            summary
          end
          # The row the approval was asked on.
          return unless @out.call_state(id)

          text = summaries.join("\n")
          @out.tool_finished(id,
                             status == 'declined' ? declined(id, text) : N.outcome(text, is_error: status == 'failed'))
        end

        def mcp_completed(id, item, status)
          begin_call(id, mcp_name(item), item['arguments'] || {})
          error = item['error']
          result = if error
                     N.outcome(N.error_message(error, 'MCP tool failed'), is_error: true)
                   else
                     r = item['result']
                     content = r.is_a?(Hash) && r.key?('content') ? r['content'] : r
                     N.outcome(N.text_of(content), is_error: status == 'failed')
                   end
          @out.tool_finished(id, result)
        end

        def turn_completed(turn)
          status = N.str(turn, 'status') || 'completed'
          interrupted = status == 'interrupted'
          close_rows(interrupted)
          if status == 'failed' && !@out.errored
            message = N.error_message(turn['error'], 'Codex turn failed')
            @out.error(message, retryable: Driver.transient?(message))
          end
          @out.ensure_turn
          used = USAGE_FIELDS.keys.to_h { |k| [k, [@total[k] - @base[k], 0].max] }
          used['steps'] = 1
          @out.usage(used) if used['total_tokens'].positive? || used['prompt_tokens'].positive? ||
                              used['completion_tokens'].positive?
          @base = @total
          @out.close_turn(interrupted ? 'interrupted' : 'end_turn')
          @out.ended = true
        end

        def close_rows(interrupted)
          @order.each do |id|
            state = @out.call_state(id)
            next if state.nil? || state[1]

            text, reason = if @denied[id] then [@denied[id], 'denied']
                           elsif interrupted then [AcpStream::INTERRUPTED_TEXT, 'interrupted']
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
