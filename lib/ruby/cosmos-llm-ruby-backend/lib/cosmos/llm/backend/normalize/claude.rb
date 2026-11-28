# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # Claude Code +--output-format stream-json+. Mirrors the Rust
      # +normalize/claude.rs+.
      #
      # - With +--include-partial-messages+, +stream_event+ frames carry the
      #   Anthropic streaming events; the +assistant+ wrapper repeats each
      #   block when it completes. Text and tool calls already streamed are
      #   not sent twice.
      # - A turn is one assistant message. Its +stop_reason+ can arrive on
      #   the +message_delta+ event, on the +assistant+ wrapper, or only on
      #   the final +result+, depending on the CLI version; the first one
      #   wins.
      # - Frames with a non-null +parent_tool_use_id+ belong to a sub-agent
      #   (the +Task+ tool). They are dropped: a sub-agent's turn ending must
      #   not end the parent's, and its output reaches the parent as the
      #   +Task+ result.
      # @api private
      class ClaudeParser
        N = Normalize

        Tool = Struct.new(:id, :name, :args, :input)

        def initialize
          @blocks = {}
          @turn_message = nil
          @streamed_text = Set.new
          @streamed_thinking = Set.new
          @tools_ready = Set.new
          @ended_messages = Set.new
        end

        def frame(out, frame)
          return out.raw_frame(frame) unless frame.json?

          v = frame.value
          return out.raw(v) if subagent?(v)

          dispatch(out, v)
        end

        private

        def dispatch(out, v)
          case [N.str(v, 'type'), N.str(v, 'subtype')]
          in ['system', 'init'] then out.session_id = N.str(v, 'session_id')
          in ['system', 'thinking_tokens']
            n = N.uint(v, 'estimated_tokens')
            out.thinking_tokens(n) if n.positive?
          in ['stream_event', _] then stream_event(out, v['event'])
          in ['assistant', _] then assistant(out, v)
          in ['user', _] then user(out, v)
          in ['result', _] then result(out, v)
          else out.raw(v)
          end
        end

        def subagent?(frame)
          parent = frame.is_a?(Hash) ? frame['parent_tool_use_id'] : nil
          case parent
          when nil then false
          when String then !parent.strip.empty?
          else true
          end
        end

        def stop_of(reason) = reason == 'tool_use' ? 'tool_use' : 'end_turn'

        # Opens a turn for +message+ unless it is the open one.
        def turn_for(out, message)
          if message.nil?
            out.ensure_turn
          elsif !(out.open? && @turn_message == message)
            out.begin_turn
            @turn_message = message
          end
        end

        def end_once(out, message, reason)
          return if message && !@ended_messages.add?(message)

          out.end_turn(stop_of(reason))
        end

        def stream_event(out, ev)
          message = @turn_message
          case N.str(ev, 'type')
          when 'message_start'
            @blocks.clear
            turn_for(out, N.str(ev['message'], 'id'))
          when 'content_block_start' then block_start(out, ev)
          when 'content_block_delta' then block_delta(out, ev, message)
          when 'content_block_stop' then block_stop(out, ev)
          when 'message_delta'
            reason = N.str(ev['delta'], 'stop_reason')
            end_once(out, message, reason) if reason
          end
        end

        def block_start(out, ev)
          out.ensure_turn
          b = ev['content_block']
          block = case N.str(b, 'type')
                  when 'text' then :text
                  when 'thinking' then :thinking
                  when 'tool_use'
                    id = N.str(b, 'id') || ''
                    name = N.str(b, 'name') || ''
                    out.tool_started(id, name)
                    input = b['input'].is_a?(Hash) && !b['input'].empty? ? b['input'] : nil
                    Tool.new(id, name, +'', input)
                  else :other
                  end
          @blocks[N.uint(ev, 'index')] = block
        end

        def block_delta(out, ev, message)
          d = ev['delta']
          case N.str(d, 'type')
          when 'text_delta'
            @streamed_text << message if message
            out.text(N.str(d, 'text') || '')
          when 'thinking_delta'
            t = N.str(d, 'thinking') || ''
            # Empty deltas are common and must not stand in for the
            # reasoning the wrapper may still carry.
            unless t.empty?
              @streamed_thinking << message if message
              out.thinking(t)
            end
          when 'input_json_delta'
            part = N.str(d, 'partial_json') || ''
            block = @blocks[N.uint(ev, 'index')]
            if block.is_a?(Tool)
              block.args << part
              out.tool_args_delta(block.id, part)
            end
          end
        end

        def block_stop(out, ev)
          block = @blocks.delete(N.uint(ev, 'index'))
          return unless block.is_a?(Tool)

          parsed = if block.args.strip.empty?
                     block.input || {}
                   else
                     # Malformed streamed JSON: wait for the wrapper.
                     begin
                       JSON.parse(block.args)
                     rescue JSON::ParserError
                       nil
                     end
                   end
          out.tool_ready(block.id, block.name, parsed) if !parsed.nil? && @tools_ready.add?(block.id)
        end

        def assistant(out, frame)
          msg = frame['message']
          id = N.str(msg, 'id')
          assistant_content(out, msg, id) unless id && @ended_messages.include?(id)
          reason = N.str(msg, 'stop_reason')
          end_once(out, id || @turn_message, reason) if reason
          code = N.str(frame, 'error')
          return unless code && !code.strip.empty?

          text = N.text_of(msg.is_a?(Hash) ? msg['content'] : nil)
          out.error(text.strip.empty? ? code : text)
        end

        def assistant_content(out, msg, id)
          turn_for(out, id)
          key = id || @turn_message
          text_streamed = key && @streamed_text.include?(key)
          thinking_streamed = key && @streamed_thinking.include?(key)
          content = msg.is_a?(Hash) && msg['content'].is_a?(Array) ? msg['content'] : []
          content.each do |block|
            case N.str(block, 'type')
            when 'tool_use'
              tid = N.str(block, 'id') || ''
              out.tool_ready(tid, N.str(block, 'name') || '', block.fetch('input', {})) if @tools_ready.add?(tid)
            when 'text' then out.text(N.str(block, 'text') || '') unless text_streamed
            when 'thinking' then out.thinking(N.str(block, 'thinking') || '') unless thinking_streamed
            end
          end
        end

        def user(out, v)
          blocks = v['message'].is_a?(Hash) && v['message']['content'].is_a?(Array) ? v['message']['content'] : []
          blocks.select { |b| N.str(b, 'type') == 'tool_result' }.each do |b|
            text = N.text_of(b['content'])
            out.tool_finished(N.str(b, 'tool_use_id') || '', N.outcome(text, is_error: b['is_error'] == true))
          end
        end

        def result(out, frame)
          usage = frame['usage']
          if usage.is_a?(Hash)
            read = N.uint(usage, 'cache_read_input_tokens')
            write = N.uint(usage, 'cache_creation_input_tokens')
            turn = { 'prompt_tokens' => N.uint(usage, 'input_tokens') + read + write,
                     'completion_tokens' => N.uint(usage, 'output_tokens'), 'cache_read_tokens' => read,
                     'cache_write_tokens' => write, 'steps' => [N.uint(frame, 'num_turns'), 1].max }
            cost = N.float(frame, 'total_cost_usd')
            turn['cost'] = cost if cost
            out.usage(turn)
          end
          if frame['is_error'] == true
            # Version-stable: a rejected --resume fails before any model
            # call, so it reports no turns and no API time. Prose is only a
            # fallback (ResumeSpec#rejected_patterns).
            out.resume_rejected = true if frame['num_turns'] == 0 && frame['duration_api_ms'] == 0 # rubocop:disable Style/NumericPredicate
            out.error(failure(frame))
          else
            out.close_turn('end_turn')
          end
          out.ended = true
          @turn_message = nil
        end

        def failure(frame)
          errors = Array(frame['errors']).select { |e| e.is_a?(String) && !e.empty? }
          return errors.join("\n") unless errors.empty?

          N.error_message(frame['result'], "Claude run failed: #{N.str(frame, 'subtype') || 'error'}")
        end
      end
    end
  end
end
