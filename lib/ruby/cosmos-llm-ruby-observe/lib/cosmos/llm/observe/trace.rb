# frozen_string_literal: true

module Cosmos
  module Llm
    # Trace building. See {Cosmos::Llm::Observe}.
    module Observe
      # Builds export batches from one run's events, in the Rust +AgentEvent+
      # shape (+Tool::Loop.run(events:)+). A port of the Rust +TraceBuilder+:
      # the same events give the same trace events, ids included.
      #
      # Every event goes through an {AgentEventRedactor} before it becomes a
      # {TraceEvent}. Adjacent deltas of one stream (text, reasoning, or one
      # call's arguments or output) are merged first and redacted whole,
      # which also catches a secret split across two deltas.
      #
      # Each event gets a sequence number and a stable id
      # ({Observe.event_id}), so building the same run twice gives the same
      # ids. Turns map to observations +{run_id}/{attempt}/turn/{turn}+; a
      # turn number that does not go up starts a new attempt (a retried run
      # numbers each attempt's turns from 1). Tool events map to
      # +{run_id}/tool/{call_id}+, everything else to the run.
      #
      # @example
      #   trace = Cosmos::Llm::Observe::TraceBuilder.new('run-1').without_clock
      #   trace.push('type' => 'turn_started', 'turn' => 1)
      #   trace.push('type' => 'text_delta', 'text' => 'key sk-ant-api03-')
      #   trace.push('type' => 'text_delta', 'text' => 'abcdefghijklmnopqrstuvwxyz0123456789')
      #   batch = trace.take_batch
      #   batch.size                    # => 2
      #   batch.events[1].body['text']  # => "key [REDACTED:anthropic]"
      class TraceBuilder
        # The default clock: Unix milliseconds.
        WALL_CLOCK = -> { (Time.now.to_r * 1000).floor }

        # Types whose consecutive events are one stream.
        DELTAS = { 'text_delta' => 'text', 'thinking_delta' => 'text', 'tool_call_args_delta' => 'delta',
                   'tool_output_delta' => 'chunk' }.freeze

        # Types that belong to a model call.
        MODEL_CALL = %w[turn_started text_delta thinking_delta usage turn_finished].freeze

        # @return [String]
        attr_reader :run_id

        # @return [AgentEventRedactor]
        attr_reader :redactor

        # @param run_id [String]
        # @param redactor [AgentEventRedactor]
        # @param clock [#call, nil] Unix milliseconds for each event; nil
        #   leaves timestamps unset
        def initialize(run_id, redactor: AgentEventRedactor.new, clock: WALL_CLOCK)
          @run_id = run_id.to_s
          @redactor = redactor
          @clock = clock
          @seq = 0
          @attempt = 1
          @turn = 0
          @pending = nil
          @out = []
        end

        # Leaves timestamps unset unless given to {#push_at}, for output that
        # is byte-for-byte repeatable.
        #
        # @return [self]
        def without_clock
          @clock = nil
          self
        end

        # Adds one event, stamped now.
        #
        # @param event [Hash]
        # @return [self]
        def push(event) = push_at(event, @clock&.call)

        # Lets a builder stand where an +events:+ sink goes.
        alias << push

        # Adds one event that happened at +timestamp_ms+ (Unix milliseconds).
        #
        # @return [self]
        def push_at(event, timestamp_ms)
          event = Observe.plain_json(event)
          return self if @pending && merged?(@pending.first, event)

          flush
          DELTAS.key?(event['type']) ? @pending = [event, timestamp_ms] : emit(event, timestamp_ms)
          self
        end

        # Everything added so far, as a batch. Later events continue the same
        # sequence.
        #
        # @return [ExportBatch]
        def take_batch
          flush
          out = @out
          @out = []
          Observe.redacted_batch(out)
        end

        private

        # Appends +event+ to +pending+ when both are deltas of one stream.
        def merged?(pending, event)
          field = DELTAS[event['type']]
          return false unless field && pending['type'] == event['type'] && pending['call_id'] == event['call_id']

          pending[field] = "#{pending[field]}#{event[field]}"
          true
        end

        def flush
          return unless @pending

          event, at = @pending
          @pending = nil
          emit(event, at)
        end

        def emit(event, timestamp_ms)
          if event['type'] == 'turn_started'
            @attempt += 1 if event['turn'].to_i <= @turn
            @turn = event['turn'].to_i
          end
          kind, observation = observation(event)
          body = @redactor.redact_event(event)
          @out << TraceEvent.build(@run_id, @seq, kind, observation, body['type'] || 'unknown', body,
                                   timestamp_ms: timestamp_ms)
          @seq += 1
        end

        def observation(event)
          id = call_id(event)
          return [:tool, "#{@run_id}/tool/#{id}"] if id
          return [:model_call, "#{@run_id}/#{@attempt}/turn/#{@turn}"] if MODEL_CALL.include?(event['type'])

          [:task_run, @run_id]
        end

        def call_id(event)
          case event['type']
          when 'tool_call_started', 'tool_call_args_delta', 'tool_call_ready', 'tool_call_target', 'tool_in_flight',
               'approval_resolved', 'tool_started', 'tool_output_delta', 'tool_finished'
            event['call_id']
          when 'approval_requested' then event.dig('request', 'call_id')
          end
        end
      end
    end
  end
end
