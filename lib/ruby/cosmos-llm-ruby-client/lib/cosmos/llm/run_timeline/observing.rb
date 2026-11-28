# frozen_string_literal: true

module Cosmos
  module Llm
    # Lifecycle marks and phases of a run; see +cosmos/llm/run_timeline.rb+.
    class RunTimeline
      # How a {RunTimeline} reads events: {#observe_at}, the port of the
      # Rust +observe_produced+. Included into {RunTimeline}.
      module Observing
        # The handler of each event type the timeline reads; any other type
        # is ignored.
        HANDLERS = {
          'turn_started' => :on_turn_started,
          'text_delta' => :on_text,
          'thinking_delta' => :on_text,
          'tool_call_started' => :on_call_started,
          'tool_call_args_delta' => :on_args,
          'usage' => :on_model_event,
          'thinking_tokens' => :on_model_event,
          'tool_call_target' => :on_model_event,
          'tool_in_flight' => :on_in_flight,
          'approval_requested' => :on_approval_requested,
          'approval_resolved' => :on_approval_resolved,
          'tool_started' => :on_tool_started,
          'tool_finished' => :on_tool_finished,
          'turn_finished' => :on_finalize,
          'error' => :on_finalize
        }.freeze

        # Feeds one event that arrived at +at_us+. +produced_us+ is the
        # producer's own start time, when it gives one: it wins over arrival
        # for marks and for the start of a tool interval (a protocol that
        # reports a tool only once it has finished).
        #
        # @param event [Hash] an AgentEvent in its serde shape
        # @param at_us [Integer] arrival, in microseconds since the run started
        # @param produced_us [Integer, nil]
        # @return [self]
        def observe_at(event, at_us, produced_us: nil)
          @last_event_us = [@last_event_us, at_us].max
          handler = HANDLERS[Observing.field(event, :type).to_s]
          send(handler, event, produced_us || at_us, at_us, produced_us) if handler
          self
        end

        # Reads +key+ from a hash with string or symbol keys.
        #
        # @api private
        def self.field(hash, key)
          return nil unless hash.is_a?(Hash)

          hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym]
        end

        private

        def id_of(event) = Observing.field(event, :call_id).to_s

        def on_turn_started(_event, at, _arrival, _produced)
          stamp(:model_call_start, at)
          @last_phase = @marks.key?(:first_model_event) ? :stream_output : :first_event_wait
        end

        def on_text(event, at, _arrival, _produced)
          on_model_event(event, at)
          return if Observing.field(event, :text).to_s.empty?

          stamp(:first_token, at)
          stamp(:first_visible_output, at)
        end

        def on_call_started(event, at, *)
          on_model_event(event, at)
          stamp(:first_tool_call, at)
        end

        def on_args(event, at, *)
          on_model_event(event, at)
          stamp(:first_token, at) unless Observing.field(event, :delta).to_s.empty?
        end

        def on_model_event(_event, at, *)
          stamp(:first_model_event, at)
          @last_phase = :stream_output unless any_open?
        end

        # A foreign agent's call that is already running: called and started at once.
        def on_in_flight(event, at, *)
          on_call_started(event, at)
          on_tool_started(event, at)
        end

        def on_approval_requested(event, at, *)
          open_interval(@approvals, Observing.field(Observing.field(event, :request), :call_id).to_s, at)
          @last_phase = :approval_wait
        end

        def on_approval_resolved(event, _at, arrival, _produced)
          close_interval(@approvals, id_of(event), arrival)
          settle
        end

        def on_tool_started(event, at, *)
          stamp(:first_tool_start, at)
          open_interval(@tools, id_of(event), at)
          @last_phase = :tool_execution
        end

        def on_tool_finished(event, _at, arrival, produced)
          id = id_of(event)
          stamp(:first_tool_result, arrival)
          # Reported after the fact: the whole span in one event.
          if produced && @tools.none? { |i| i.call_id == id }
            stamp(:first_tool_start, produced)
            open_interval(@tools, id, produced)
          end
          close_interval(@tools, id, arrival)
          settle
        end

        def on_finalize(_event, _at, arrival, _produced)
          stamp(:finalize_start, arrival)
          @last_phase = :finalize
        end

        # After an interval closes: stay in whatever is still open.
        def settle
          @last_phase = if @tools.any?(&:open?) then :tool_execution
                        elsif @approvals.any?(&:open?) then :approval_wait
                        else :stream_output
                        end
        end

        def any_open? = @tools.any?(&:open?) || @approvals.any?(&:open?)

        def open_interval(list, call_id, at)
          list << Interval.new(call_id: call_id, start_us: at) unless list.any? { |i| i.call_id == call_id && i.open? }
        end

        def close_interval(list, call_id, at)
          index = list.rindex { |i| i.call_id == call_id && i.open? }
          list[index] = list[index].with(end_us: [at, list[index].start_us].max) if index
        end
      end

      include Observing
    end
  end
end
