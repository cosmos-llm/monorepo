# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # Gemini CLI +--output-format stream-json+. Mirrors the Rust
      # +normalize/gemini.rs+.
      #
      # +init+ carries the session id, assistant +message+ frames are text
      # deltas, +tool_use+ and +tool_result+ pair by +tool_id+, and one
      # +result+ ends the run with its stats.
      # @api private
      class GeminiParser
        N = Normalize

        def frame(out, frame)
          return out.raw_frame(frame) unless frame.json?

          v = frame.value
          case N.str(v, 'type')
          when 'init' then out.session_id = N.str(v, 'session_id')
          when 'message' then out.text(N.str(v, 'content') || '') if N.str(v, 'role') == 'assistant'
          when 'tool_use'
            out.tool_ready(N.str(v, 'tool_id') || '', N.str(v, 'tool_name') || '', v.fetch('parameters', {}))
          when 'tool_result' then tool_result(out, v)
          when 'error' then error(out, v)
          when 'result' then result(out, v)
          else out.raw(v)
          end
        end

        private

        def tool_result(out, v)
          failed = N.str(v, 'status') == 'error' || !v['error'].nil?
          result = if failed
                     N.outcome(N.error_message(v['error'], 'tool failed'), is_error: true)
                   else
                     N.outcome(N.str(v, 'output') || '')
                   end
          out.tool_finished(N.str(v, 'tool_id') || '', result)
        end

        def error(out, v)
          return out.raw(v) if N.str(v, 'severity') == 'warning'

          out.error(N.error_message(v.fetch('message') { v['error'] }, 'Gemini CLI error'))
        end

        def result(out, v)
          out.error(N.error_message(v['error'], 'Gemini CLI error')) if N.str(v, 'status') == 'error'
          stats = v['stats']
          if stats.is_a?(Hash)
            out.ensure_turn
            out.usage('prompt_tokens' => N.uint(stats, 'input_tokens'),
                      'completion_tokens' => N.uint(stats, 'output_tokens'),
                      'total_tokens' => N.uint(stats, 'total_tokens'),
                      'cache_read_tokens' => N.uint(stats, 'cached'), 'steps' => 1)
          end
          out.close_turn('end_turn')
          out.ended = true
        end
      end
    end
  end
end
