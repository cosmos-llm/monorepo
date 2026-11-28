# frozen_string_literal: true

require 'cosmos/llm/run_timeline'

module Cosmos
  module Llm
    # Lifecycle marks for a {Chat} ({RunTimeline}). Included into {Chat}
    # after {ChatInput}, whose tool runs it wraps.
    #
    # A chat given a {RunTimeline::Recorder} feeds it the same events, in
    # the Rust +AgentEvent+ shape, that +Tool::Loop+ logs: +turn_started+
    # before each request, a +text_delta+ / +thinking_delta+ per streamed
    # chunk (or one for the whole reply when it did not stream),
    # +turn_finished+ for a reply without tool calls, and +tool_started+ /
    # +tool_finished+ around each tool the chat runs. The recorder is not
    # data: it stays on the chat object, out of {Chat#state}.
    #
    # The chat does not seal the timeline; whoever owns the run does, with
    # {RunTimeline::Recorder#finish}.
    #
    # @example
    #   chat = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6').with_timeline
    #   chat.ask('Hi') { |chunk| print chunk }
    #   chat.timeline.finish.time_to_first_token # => microseconds
    module ChatTimeline
      # Starts feeding +recorder+ (a new one by default); nil stops.
      #
      # @param recorder [RunTimeline::Recorder, #observe, nil]
      # @return [self]
      def with_timeline(recorder = RunTimeline::Recorder.new)
        @timeline = recorder
        @timeline_turns = 0
        self
      end

      # @return [RunTimeline::Recorder, nil] what {#with_timeline} set
      def timeline = @timeline

      private

      def timeline_event(type, **fields)
        @timeline&.observe({ 'type' => type, **fields.transform_keys(&:to_s) })
      end

      # Around one request: +turn_started+ first, deltas as they stream,
      # the reply's text when nothing streamed.
      def timeline_request(block)
        return yield(block) unless @timeline

        timeline_event('turn_started', turn: @timeline_turns += 1)
        streamed = false
        watched = block && proc do |chunk|
          streamed = true
          timeline_chunk(chunk.delta, chunk.thinking.respond_to?(:text) ? chunk.thinking.text : nil)
          block.call(chunk)
        end
        yield(watched).tap { |reply| timeline_reply(reply, streamed) }
      end

      def timeline_chunk(text, thinking)
        timeline_event('thinking_delta', text: thinking) if thinking
        timeline_event('text_delta', text: text)
      end

      def timeline_reply(reply, streamed)
        unless streamed
          thinking = reply.content.grep(Block::Thinking).map(&:text).join
          timeline_chunk(reply.text.to_s, (thinking unless thinking.empty?))
        end
        return if reply.tool_call?

        timeline_event('turn_finished', turn: @timeline_turns, stop: { 'type' => 'end_turn' })
      end

      # A call the chat runs (or resumes): an interval, also when it pauses.
      def execute_call(call, state)
        timeline_event('tool_started', call_id: call.id.to_s)
        super
      ensure
        timeline_event('tool_finished', call_id: call.id.to_s)
      end

      # A call answered without running: a result, no interval.
      def add_result(call, content, failure, turn_end: nil)
        timeline_event('tool_finished', call_id: call.id.to_s)
        super
      end
    end
  end
end
