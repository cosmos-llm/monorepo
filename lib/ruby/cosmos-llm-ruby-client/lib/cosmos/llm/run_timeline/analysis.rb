# frozen_string_literal: true

module Cosmos
  module Llm
    # Lifecycle marks and phases of a run; see +cosmos/llm/run_timeline.rb+.
    class RunTimeline
      # What a {RunTimeline} says about its run: time to first token,
      # occupancy, {#phases} (version {RUN_PHASE_SCHEMA_VERSION}) and the
      # {#bottleneck}. Included into {RunTimeline}.
      #
      # | Phase              | From                | To |
      # |--------------------|---------------------|----|
      # | +startup+          | run start           | +model_call_start+ |
      # | +first_event_wait+ | +model_call_start+  | +first_model_event+ |
      # | +stream_output+    | +first_model_event+ | +finalize_start+, minus tool and approval occupancy |
      # | +approval_wait+    | union of approval intervals, clipped to the active window | |
      # | +tool_execution+   | union of tool intervals, clipped to the active window | |
      # | +finalize+         | +finalize_start+    | +run_end+ |
      module Analysis
        # @return [Integer, nil] microseconds from the first model call to the first token
        def time_to_first_token = between(mark(:model_call_start), mark(:first_token))

        # @return [Integer, nil] microseconds from the run's start to the first visible output
        def time_to_first_visible_output = between(0, mark(:first_visible_output))

        # @return [Integer] the run's duration so far, in microseconds
        def total_us = end_us

        # @return [Occupancy] tool time inside the active window, as an interval union
        def tool_occupancy = occupancy(tools)

        # @return [Occupancy] approval waiting inside the active window, as an interval union
        def approval_occupancy = occupancy(approvals)

        # Each phase whose boundaries were observed, in run order.
        #
        # @return [Array<Phase>]
        def phases
          start = mark(:model_call_start)
          [phase(:startup, start), phase(:first_event_wait, between(start, mark(:first_model_event))),
           *window_phases, phase(:finalize, between(mark(:finalize_start), mark(:run_end)))].compact
        end

        # @return [Phase, nil] the longest phase; ties go to the earlier one
        def bottleneck = phases.reduce { |best, p| p.duration_us > best.duration_us ? p : best }

        # The union of +intervals+ clipped to +[start, finish]+; an open one
        # ends at +open_end+.
        #
        # @api private
        # @return [Integer]
        def self.union_within(intervals, start, finish, open_end)
          clipped = intervals.map { |i| [[i.start_us, start].max, [i.end_us || open_end, finish].min] }
          cursor = 0
          clipped.select { |s, e| e > s }.sort.sum do |s, e|
            s = [s, cursor].max
            next 0 unless e > s

            cursor = e
            e - s
          end
        end

        private

        def phase(name, duration) = duration && Phase.new(name, duration)

        def window_phases
          window = active_window
          return [] unless window

          from, to = window
          busy = Analysis.union_within(tools + approvals, from, to, end_us)
          [phase(:stream_output, [to - from - busy, 0].max),
           occupied(:approval_wait, approvals), occupied(:tool_execution, tools)]
        end

        def occupied(name, intervals) = intervals.empty? ? nil : phase(name, occupancy(intervals).duration_us)

        def end_us = mark(:run_end) || last_event_us

        # +first_model_event+ to +finalize_start+ (or the end so far).
        def active_window
          start = mark(:first_model_event)
          start && [start, [mark(:finalize_start) || end_us, start].max]
        end

        def occupancy(intervals)
          window = active_window
          Occupancy.new(window ? Analysis.union_within(intervals, *window, end_us) : 0, OCCUPANCY_METHOD)
        end

        def between(from, to) = from && to ? [to - from, 0].max : nil
      end

      include Analysis
    end
  end
end
