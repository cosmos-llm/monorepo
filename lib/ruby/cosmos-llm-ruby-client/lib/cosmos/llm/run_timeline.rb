# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # Lifecycle marks and phase timing for one run: time to first token,
    # first visible output, tool occupancy, and where the time went. Mirrors
    # the Rust +RunTimeline+ (+cosmos-llm-rust-tool/src/timeline.rs+) and
    # round-trips its +tests/golden/run_timeline.json+.
    #
    # A timeline is filled from a run's own events, in the Rust +AgentEvent+
    # serde shape (+{"type" => "text_delta", "text" => "..."}+, string or
    # symbol keys; {Observing}). It is data only: times are microseconds
    # since the run started, so a timeline serializes, compares and replays
    # without a clock. {Recorder} is the clock-holding half that
    # +Tool::Loop+ and a {Chat} ({ChatTimeline#with_timeline}) feed.
    #
    # ## Marks
    #
    # A mark is a point in time, stamped once: +first_*+ marks keep the
    # first stamp, +finalize_start+ and +run_end+ the last.
    #
    # - +first_token+ is the first delta that carries characters (text,
    #   reasoning or tool arguments); +first_model_event+ is any frame at
    #   all, including the empty +thinking_delta+ frames some providers send
    #   before they say anything.
    # - +first_visible_output+ is the first text or reasoning delta with
    #   characters in it.
    #
    # ## Phases
    #
    # {#phases} ({Analysis}) splits the run into +startup+,
    # +first_event_wait+, +stream_output+, +approval_wait+,
    # +tool_execution+ and +finalize+ under boundary definitions versioned
    # by {RUN_PHASE_SCHEMA_VERSION}, which each timeline stores. Tool time is
    # the union of intervals clipped to the active window, not their sum:
    # two parallel 1s tools in a 1.5s window occupy 1.5s.
    #
    # A run retried with +Tool::Loop.run(run_retry:)+ is one timeline: each
    # attempt's turns start again at 1, which the marks do not care about,
    # and an attempt's +error+ only moves +finalize_start+, which a later
    # +turn_finished+ moves again.
    #
    # @example
    #   t = Cosmos::Llm::RunTimeline.new
    #   t.observe_at({ 'type' => 'turn_started', 'turn' => 1 }, 10_000)
    #   t.observe_at({ 'type' => 'thinking_delta', 'text' => '' }, 200_000)
    #   t.observe_at({ 'type' => 'text_delta', 'text' => 'Hi' }, 900_000)
    #   t.seal(1_000_000)
    #   t.mark(:first_visible_output) # => 900000
    #   t.time_to_first_token         # => 890000
    #   t.bottleneck.name             # => :stream_output
    class RunTimeline
      # The version of the phase boundary definitions. Bumped whenever a
      # boundary in {#phases} changes meaning.
      RUN_PHASE_SCHEMA_VERSION = 1

      # The marks, in the Rust enum's order (the order {#to_h} writes them).
      MARKS = %i[run_start model_call_start first_model_event first_token first_visible_output first_tool_call
                 first_tool_start first_tool_result finalize_start run_end].freeze

      # Marks a later stamp replaces.
      KEEPS_LAST = %i[finalize_start run_end].freeze

      # The phase names, in run order.
      PHASE_NAMES = %i[startup first_event_wait stream_output approval_wait tool_execution finalize].freeze

      # How {Occupancy} is computed: the union of intervals, each clipped to
      # the window; an interval still open ends at the run's end so far.
      OCCUPANCY_METHOD = :interval_union_clipped_v1

      # One phase and how long it took, in microseconds.
      Phase = Data.define(:name, :duration_us) do
        # @return [Hash] the Rust serde shape
        def to_h = { 'name' => name.to_s, 'duration_us' => duration_us }
      end

      # Wall-clock time some kind of work occupied, and how that was worked out.
      Occupancy = Data.define(:duration_us, :method) do
        # @return [Hash] the Rust serde shape
        def to_h = { 'duration_us' => duration_us, 'method' => method.to_s }
      end

      # One span of work: a tool call or an approval wait. +end_us+ is nil
      # while it is open.
      Interval = Data.define(:call_id, :start_us, :end_us) do
        def initialize(call_id:, start_us:, end_us: nil)
          super(call_id: call_id.to_s, start_us: Integer(start_us), end_us: end_us && Integer(end_us))
        end

        # @param hash [Hash] string or symbol keys
        # @return [Interval]
        def self.from_h(hash) = new(**hash.to_h.transform_keys(&:to_sym))

        # @return [Hash] the Rust serde shape; an open end is left out
        def to_h = { 'call_id' => call_id, 'start_us' => start_us, 'end_us' => end_us }.compact

        # @return [Boolean] whether it has not ended yet
        def open? = end_us.nil?
      end

      # @return [Integer] {RUN_PHASE_SCHEMA_VERSION} when it was built
      attr_reader :schema_version

      # @return [Hash{Symbol => Integer}] each mark seen, in microseconds
      attr_reader :marks

      # @return [Array<Interval>] tool executions, in the order they started
      attr_reader :tools

      # @return [Array<Interval>] approval waits, in the order they started
      attr_reader :approvals

      # @return [Symbol, nil] the phase at the latest event: where a hung run stalled
      attr_reader :last_phase

      # @return [Integer] the latest event, in microseconds
      attr_reader :last_event_us

      # An empty timeline with +run_start+ at zero.
      def initialize
        @schema_version = RUN_PHASE_SCHEMA_VERSION
        @marks = { run_start: 0 }
        @tools = []
        @approvals = []
        @last_phase = :startup
        @last_event_us = 0
      end

      # @param hash [Hash] the Rust serde shape, string or symbol keys
      # @return [RunTimeline]
      def self.from_h(hash) = new.tap { |t| t.send(:load, hash.to_h.transform_keys(&:to_s)) }

      # @param json [String]
      # @return [RunTimeline]
      def self.from_json(json) = from_h(JSON.parse(json))

      # @return [Hash] the Rust serde shape: marks in enum order, empty
      #   interval lists and a nil phase left out
      def to_h
        { 'schema_version' => schema_version, 'marks' => marks_h,
          'tools' => intervals_h(tools), 'approvals' => intervals_h(approvals),
          'last_phase' => last_phase&.to_s, 'last_event_us' => last_event_us }.compact
      end

      def to_json(*args) = to_h.to_json(*args)

      def ==(other) = other.is_a?(RunTimeline) && to_h == other.to_h
      alias eql? ==

      def hash = to_h.hash

      # @return [RunTimeline] a deep copy
      def dup = RunTimeline.from_h(to_h)

      # Stamps +mark+ at +at_us+: a +first_*+ mark keeps its first stamp,
      # +finalize_start+ and +run_end+ their last.
      #
      # @param mark [Symbol, String]
      # @param at_us [Integer]
      # @return [self]
      def stamp(mark, at_us)
        mark = mark.to_sym
        KEEPS_LAST.include?(mark) ? @marks[mark] = at_us : @marks[mark] ||= at_us
        self
      end

      # @param mark [Symbol, String]
      # @return [Integer, nil] when +mark+ was stamped, in microseconds
      def mark(mark) = @marks[mark.to_sym]

      # Ends the run at +at_us+. Intervals still open are clipped there.
      #
      # @param at_us [Integer]
      # @return [self]
      def seal(at_us)
        @last_event_us = [@last_event_us, at_us].max
        stamp(:finalize_start, at_us) unless @marks.key?(:finalize_start)
        stamp(:run_end, at_us)
        @last_phase = :finalize
        self
      end

      private

      def load(hash)
        @schema_version = hash.fetch('schema_version')
        @marks = hash.fetch('marks', {}).to_h { |k, v| [k.to_sym, Integer(v)] }
        @tools, @approvals = %w[tools approvals].map { |k| hash.fetch(k, []).map { |i| Interval.from_h(i) } }
        @last_phase = hash['last_phase']&.to_sym
        @last_event_us = Integer(hash.fetch('last_event_us', 0))
      end

      def marks_h = @marks.sort_by { |k, _| MARKS.index(k) || MARKS.size }.to_h { |k, v| [k.to_s, v] }

      def intervals_h(list) = list.empty? ? nil : list.map(&:to_h)
    end
  end
end

require 'cosmos/llm/run_timeline/observing'
require 'cosmos/llm/run_timeline/analysis'
require 'cosmos/llm/run_timeline/recorder'
