# frozen_string_literal: true

module Cosmos
  module Llm
    # Lifecycle marks and phases of a run; see +cosmos/llm/run_timeline.rb+.
    class RunTimeline
      # The clock half of a {RunTimeline}: stamps each event with the time
      # since the recorder was made. Thread-safe, so tools on worker threads
      # can report their start and end. The Rust +TimelineRecorder+.
      #
      # The clock is injectable: any callable returning monotonic
      # microseconds. The default reads +CLOCK_MONOTONIC+.
      #
      # @example With a fake clock
      #   now = 0
      #   rec = Cosmos::Llm::RunTimeline::Recorder.new(clock: -> { now })
      #   rec.observe('type' => 'turn_started', 'turn' => 1)
      #   now = 250_000
      #   rec.observe('type' => 'text_delta', 'text' => 'Hi')
      #   rec.finish.time_to_first_token # => 250000
      class Recorder
        # The default clock: monotonic microseconds.
        MONOTONIC = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond) }

        # @param clock [#call] returns monotonic microseconds
        def initialize(clock: MONOTONIC)
          @clock = clock
          @start = Integer(clock.call)
          @timeline = RunTimeline.new
          @lock = Mutex.new
          @sealed = false
        end

        # @return [Integer] microseconds since the recorder was made
        def elapsed_us = [Integer(@clock.call) - @start, 0].max

        # Feeds one event, stamped now. Ignored once sealed.
        #
        # @param event [Hash] an AgentEvent in its serde shape
        # @param produced_us [Integer, nil] the producer's start, in this
        #   recorder's microseconds ({#elapsed_us}). Positional, so an
        #   event written as bare string-keyed pairs is not taken for
        #   keywords.
        # @return [self]
        def observe(event, produced_us = nil)
          at = elapsed_us
          @lock.synchronize { @timeline.observe_at(event, at, produced_us: produced_us) unless @sealed }
          self
        end

        # Lets a recorder stand where an event sink goes.
        alias << observe

        # Stamps +mark+ now.
        #
        # @param mark [Symbol]
        # @return [self]
        def stamp(mark)
          at = elapsed_us
          @lock.synchronize { @timeline.stamp(mark, at) unless @sealed }
          self
        end

        # @return [RunTimeline] a copy of the timeline so far
        def timeline = @lock.synchronize { @timeline.dup }

        # @return [Boolean] whether {#finish} has run
        def sealed? = @sealed

        # Seals the timeline now, once; later calls return the same value.
        #
        # @return [RunTimeline] a copy of the sealed timeline
        def finish
          at = elapsed_us
          @lock.synchronize do
            @timeline.seal(at) unless @sealed
            @sealed = true
            @timeline.dup
          end
        end
      end
    end
  end
end
