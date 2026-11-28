# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # Codex +exec --json+. Mirrors the Rust +normalize/codex.rs+.
      #
      # +thread.started+ carries the session id. One +turn.started+ ...
      # +turn.completed+ is one turn; items inside it are reasoning, messages
      # and tool calls (+command_execution+, +file_change+, +mcp_tool_call+,
      # +web_search+). A web search's query is only known when it completes,
      # so it starts as +tool_in_flight+.
      # @api private
      class CodexParser
        N = Normalize

        def initialize
          @last_was_message = false
          @last_message_newline = false
        end

        def frame(out, frame)
          return out.raw_frame(frame) unless frame.json?

          v = frame.value
          case N.str(v, 'type')
          when 'thread.started' then out.session_id = N.str(v, 'thread_id')
          when 'turn.started'
            @last_was_message = false
            out.begin_turn
          when 'item.started' then started(out, v['item']) if v['item']
          when 'item.completed' then completed(out, v['item']) if v['item']
          when 'turn.completed' then turn_completed(out, v['usage'])
          when 'turn.failed', 'error' then failed(out, v)
          else out.raw(v)
          end
        end

        private

        def turn_completed(out, usage)
          out.ensure_turn
          out.usage('prompt_tokens' => N.uint(usage, 'input_tokens'),
                    'completion_tokens' => N.uint(usage, 'output_tokens'),
                    'cache_read_tokens' => N.uint(usage, 'cached_input_tokens'),
                    'reasoning_tokens' => N.uint(usage, 'reasoning_output_tokens'), 'steps' => 1)
          out.close_turn('end_turn')
          out.ended = true
        end

        def failed(out, v)
          message = N.error_message(v.fetch('error') { v['message'] }, 'Codex turn failed')
          # Codex reports its own reconnect loop as error frames.
          if message.start_with?('Reconnecting')
            out.raw(v)
          elsif !out.errored
            out.error(message)
          end
        end

        def changes(item)
          id = N.str(item, 'id') || ''
          list = item['changes'].is_a?(Array) ? item['changes'] : []
          list.each_with_index.map do |c, i|
            ["#{id}##{i}", { 'path' => N.str(c, 'path') || '', 'kind' => N.str(c, 'kind') || 'update' }]
          end
        end

        def mcp_name(item) = "mcp__#{N.str(item, 'server') || 'unknown'}__#{N.str(item, 'tool') || 'unknown'}"

        def started(out, item)
          id = N.str(item, 'id') || ''
          case N.str(item, 'type')
          when 'command_execution'
            out.tool_ready(id, 'command_execution', { 'command' => N.str(item, 'command') || '' })
          when 'file_change'
            changes(item).each { |cid, input| out.tool_ready(cid, 'file_change', input) }
          when 'mcp_tool_call' then out.tool_ready(id, mcp_name(item), item.fetch('arguments', {}))
          when 'web_search' then out.tool_in_flight(id, 'web_search')
          else return
          end
          @last_was_message = false
        end

        def completed(out, item)
          id = N.str(item, 'id') || ''
          kind = N.str(item, 'type') || ''
          @last_was_message = false unless %w[agent_message error todo_list].include?(kind)
          case kind
          when 'reasoning' then out.thinking(N.str(item, 'text') || '')
          when 'agent_message' then message(out, N.str(item, 'text') || '')
          when 'command_execution' then command(out, id, item)
          when 'file_change' then file_change(out, item)
          when 'mcp_tool_call' then mcp_call(out, id, item)
          when 'web_search' then web_search(out, id, item)
          # Non-fatal notices and plan updates have no event of their own.
          else out.raw('type' => 'item.completed', 'item' => item)
          end
        end

        def message(out, text)
          return if text.empty?

          # Consecutive messages need a line break between them.
          out.text("\n") if @last_was_message && !@last_message_newline && !text.start_with?("\n")
          out.text(text)
          @last_was_message = true
          @last_message_newline = text.end_with?("\n")
        end

        def command(out, id, item)
          started(out, item)
          output = N.text_of(item['aggregated_output'])
          code = N.int(item, 'exit_code')
          result = if code
                     N.outcome(output, display: { 'exit_code' => code })
                   else
                     N.outcome(output, is_error: N.str(item, 'status') == 'failed')
                   end
          out.tool_finished(id, result)
        end

        def file_change(out, item)
          failed = N.str(item, 'status') == 'failed'
          changes(item).each do |cid, input|
            out.tool_ready(cid, 'file_change', input)
            out.tool_finished(cid, N.outcome("#{input['kind']} #{input['path']}", is_error: failed))
          end
        end

        def mcp_call(out, id, item)
          started(out, item)
          error = item['error']
          result = if error.nil?
                     r = item['result']
                     content = r.is_a?(Hash) && r.key?('content') ? r['content'] : r
                     N.outcome(N.text_of(content), is_error: N.str(item, 'status') == 'failed')
                   else
                     N.outcome(N.error_message(error, 'MCP tool failed'), is_error: true)
                   end
          out.tool_finished(id, result)
        end

        def web_search(out, id, item)
          out.tool_in_flight(id, 'web_search')
          query = N.str(item, 'query') || N.str(item['action'], 'query') || ''
          out.tool_ready(id, 'web_search', { 'query' => query })
          out.tool_finished(id, N.outcome(''))
        end
      end
    end
  end
end
