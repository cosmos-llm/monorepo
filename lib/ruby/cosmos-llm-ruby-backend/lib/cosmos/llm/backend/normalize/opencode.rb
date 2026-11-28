# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # OpenCode +run --format json+. Mirrors the Rust
      # +normalize/opencode.rs+.
      #
      # Each +step_start+ ... +step_finish+ is one model call, so one turn.
      # Every frame carries +sessionID+. A +tool_use+ frame arrives when the
      # call has settled and holds both its input and its result.
      # @api private
      class OpenCodeParser
        N = Normalize

        def frame(out, frame)
          return out.raw_frame(frame) unless frame.json?

          v = frame.value
          out.session_id ||= N.str(v, 'sessionID')
          part = v.is_a?(Hash) ? v['part'] : nil
          case N.str(v, 'type')
          when 'step_start' then out.begin_turn
          when 'text' then out.text(N.str(part, 'text') || '')
          when 'reasoning' then out.thinking(N.str(part, 'text') || '')
          when 'tool_use' then tool_use(out, part)
          when 'step_finish' then step_finish(out, part)
          when 'error' then out.error(N.error_message(v.fetch('error') { v['message'] }, 'OpenCode error'))
          else out.raw(v)
          end
        end

        private

        def tool_use(out, part)
          id = N.str(part, 'callID') || ''
          state = part.is_a?(Hash) ? part['state'] : nil
          out.tool_ready(id, N.str(part, 'tool') || '', input_of(state))
          case N.str(state, 'status')
          when 'completed'
            meta = state['metadata']
            code = meta.is_a?(Hash) ? N.int(meta, 'exit') : nil
            out.tool_finished(id, N.outcome(N.text_of(state['output']), display: code && { 'exit_code' => code }))
          when 'error'
            out.tool_finished(id, N.outcome(N.error_message(state['error'], 'tool failed'), is_error: true))
          end
        end

        def input_of(state)
          return {} unless state.is_a?(Hash) && state.key?('input')

          input = state['input']
          return input unless input.is_a?(String)

          begin
            JSON.parse(input)
          rescue JSON::ParserError
            input
          end
        end

        def step_finish(out, part)
          t = part.is_a?(Hash) ? part['tokens'] : nil
          cache = t.is_a?(Hash) ? t['cache'] : nil
          read = N.uint(cache, 'read')
          write = N.uint(cache, 'write')
          out.ensure_turn
          turn = { 'prompt_tokens' => N.uint(t, 'input') + read + write,
                   'completion_tokens' => N.uint(t, 'output') + N.uint(t, 'reasoning'), 'cache_read_tokens' => read,
                   'cache_write_tokens' => write, 'reasoning_tokens' => N.uint(t, 'reasoning'), 'steps' => 1 }
          cost = N.float(part, 'cost')
          turn['cost'] = cost if cost
          out.usage(turn)
          tool_step = N.str(part, 'reason') == 'tool-calls'
          out.close_turn(tool_step ? 'tool_use' : 'end_turn')
          out.ended = !tool_step
        end
      end
    end
  end
end
