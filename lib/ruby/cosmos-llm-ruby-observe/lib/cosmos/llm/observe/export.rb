# frozen_string_literal: true

require 'digest'
require 'json'

module Cosmos
  module Llm
    # Trace export. See {Cosmos::Llm::Observe}.
    module Observe
      # The version of the trace event shape, written in each JSONL header.
      TRACE_V = 1

      # The schema name in a trace JSONL header.
      TRACE_SCHEMA = 'cosmos-llm-trace'

      # The prefix of the event-id recipe. Changing it changes every id.
      EVENT_ID_RECIPE = 'cosmos-llm-observe/event/v1'

      # What an exported event is about.
      OBSERVATION_KINDS = %i[task_run child_agent model_call tool].freeze

      # The stable id of an exported event, byte for byte the Rust
      # +export::event_id+:
      # +sha256("cosmos-llm-observe/event/v1\n{purpose}\n{event_type}\n{body_id}")+
      # as lowercase hex.
      #
      # +purpose+ separates families (+trace+, +score+); +body_id+ names the
      # thing within the run (+{run_id}/{seq}+ for a trace event).
      #
      # @param purpose [String]
      # @param event_type [String]
      # @param body_id [String]
      # @return [String] 64 hex characters
      # @example
      #   Cosmos::Llm::Observe.event_id('trace', 'text_delta', 'run-1/0')
      #   # => "203161d747d24a21f412ccab9e034bcd6ca36fe7c16c49fafef08b995fb1287c"
      def self.event_id(purpose, event_type, body_id)
        Digest::SHA256.hexdigest("#{EVENT_ID_RECIPE}\n#{purpose}\n#{event_type}\n#{body_id}".b)
      end

      # One exported event: an id, where it belongs, and its redacted body.
      # The Rust +TraceEvent+; {#to_h} and {#to_json} write its fields in the
      # same order, and the body with sorted keys, as Rust does.
      #
      # @!attribute [r] observation_id
      #   @return [String] e.g. +{run_id}/1/turn/2+ or +{run_id}/tool/{call_id}+
      # @!attribute [r] timestamp_ms
      #   @return [Integer, nil] Unix milliseconds, if known
      TraceEvent = Data.define(:id, :run_id, :seq, :kind, :observation_id, :event_type, :timestamp_ms, :body) do
        def initialize(id:, run_id:, seq:, kind:, observation_id:, event_type:, body:, timestamp_ms: nil)
          super(id: id.to_s, run_id: run_id.to_s, seq: Integer(seq),
                kind: Observe.enum(kind, OBSERVATION_KINDS, 'observation kind'), observation_id: observation_id.to_s,
                event_type: event_type.to_s, timestamp_ms: timestamp_ms, body: Observe.sorted_json(body).freeze)
        end

        # A trace event with its id from the recipe, purpose +trace+.
        #
        # @return [TraceEvent]
        def self.build(run_id, seq, kind, observation_id, event_type, body, timestamp_ms: nil)
          new(id: Observe.event_id('trace', event_type, "#{run_id}/#{seq}"), run_id: run_id, seq: seq, kind: kind,
              observation_id: observation_id, event_type: event_type, body: body, timestamp_ms: timestamp_ms)
        end

        # @param hash [Hash] the serde shape
        # @return [TraceEvent]
        def self.from_h(hash)
          h = hash.to_h.transform_keys(&:to_s)
          new(**members.to_h { |m| [m, h[m.to_s]] })
        end

        # @return [Hash] the serde shape, Rust's field order; no timestamp when unknown
        def to_h
          { 'id' => id, 'run_id' => run_id, 'seq' => seq, 'kind' => kind.to_s, 'observation_id' => observation_id,
            'event_type' => event_type, 'timestamp_ms' => timestamp_ms, 'body' => body }.compact
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # Redacted events, ready for an exporter.
      #
      # A batch can only be built through a redacting path: {TraceBuilder}
      # (through an {AgentEventRedactor}), {Feedback#to_batch}, {BusTrace},
      # or {.masked} for anything else. There is no +from_h+, so nothing
      # unredacted can be passed off as one.
      class ExportBatch
        include Enumerable

        # Builds a batch from events of any origin by masking every string in
        # each body (secrets, PII and home paths). Ids, run ids and types are
        # kept. It knows no tool policy, so it masks rather than drops.
        #
        # @param redactor [Redactor]
        # @param events [Array<TraceEvent>]
        # @return [Array(ExportBatch, Hash{String => Integer})] the batch and what was masked
        def self.masked(redactor, events)
          counts = {}
          masked = events.map { |e| e.with(body: Observe.sorted_json(Observe.mask_value(redactor, e.body, counts))) }
          [new(masked), Observe.sorted_counts(counts)]
        end

        # Wraps events that have already been through a redactor. Private:
        # the redacting builders reach it through {Observe.redacted_batch}.
        def self.redacted(events) = new(events)

        def initialize(events)
          @events = events.dup.freeze
        end
        private_class_method :new, :redacted

        # @return [Array<TraceEvent>] the events, in order
        attr_reader :events

        # @return [Array<String>] the events' ids, in order
        def ids = @events.map(&:id)

        def each(&) = @events.each(&)

        # @return [Integer]
        def size = @events.size
        alias length size

        def empty? = @events.empty?

        # @return [ExportBatch] this batch and +other+, still redacted
        def +(other) = Observe.redacted_batch(@events + other.events)

        # @return [ExportBatch] the events the block keeps, still redacted
        def select_events(&) = Observe.redacted_batch(@events.select(&))

        # @return [Array<Hash>] the events' serde shapes
        def to_a_h = @events.map(&:to_h)

        def ==(other) = other.is_a?(ExportBatch) && events == other.events
      end

      # Why an event was not delivered: the Rust +DropReason+, tagged by
      # +type+ (+io+, +encode+, +rejected+, +retries_exhausted+, +transport+).
      DropReason = Data.define(:type, :message, :status, :attempts) do
        def initialize(type:, message: nil, status: nil, attempts: nil)
          super(type: Observe.enum(type, DropReason::TYPES, 'drop reason'), message: message&.to_s, status: status,
                attempts: attempts)
        end

        def self.io(message) = new(type: :io, message: message)
        def self.encode(message) = new(type: :encode, message: message)
        def self.rejected(message, status: nil) = new(type: :rejected, status: status, message: message)
        def self.retries_exhausted(status, attempts) = new(type: :retries_exhausted, status: status, attempts: attempts)
        def self.transport(message) = new(type: :transport, message: message)

        # @param hash [Hash]
        # @return [DropReason]
        def self.from_h(hash)
          h = hash.to_h.transform_keys(&:to_s)
          new(type: h.fetch('type'), message: h['message'], status: h['status'], attempts: h['attempts'])
        end

        # @return [Hash] the serde shape, Rust's field order
        def to_h
          case type
          when :retries_exhausted then { 'type' => 'retries_exhausted', 'status' => status, 'attempts' => attempts }
          when :rejected then { 'type' => 'rejected', 'status' => status, 'message' => message }.compact
          else { 'type' => type.to_s, 'message' => message }
          end
        end

        def to_json(*args) = to_h.to_json(*args)
      end
      DropReason::TYPES = %i[io encode rejected retries_exhausted transport].freeze

      # What happened to one event: delivered, or dropped and why. The Rust
      # +Delivery+.
      Delivery = Data.define(:id, :reason) do
        def initialize(id:, reason: nil)
          super(id: id.to_s, reason: reason.is_a?(Hash) ? DropReason.from_h(reason) : reason)
        end

        def self.delivered(id) = new(id: id)
        def self.dropped(id, reason) = new(id: id, reason: reason)

        # @param hash [Hash]
        # @return [Delivery]
        def self.from_h(hash)
          h = hash.to_h.transform_keys(&:to_s)
          raise ArgumentError, "unknown delivery #{h['type'].inspect}" unless %w[delivered dropped].include?(h['type'])

          new(id: h.fetch('id'), reason: h['type'] == 'dropped' ? DropReason.from_h(h.fetch('reason')) : nil)
        end

        # @return [Boolean]
        def delivered? = reason.nil?

        # @return [Hash] the serde shape
        def to_h
          if delivered?
            { 'type' => 'delivered',
              'id' => id }
          else
            { 'type' => 'dropped', 'id' => id, 'reason' => reason.to_h }
          end
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # Where an event's delivery stands.
      DELIVERY_STATUSES = %i[pending delivered dropped].freeze

      # One event's delivery record.
      DeliveryRecord = Data.define(:idempotency_key, :status, :attempts) do
        def initialize(idempotency_key:, status:, attempts: 0)
          super(idempotency_key: idempotency_key.to_s,
                status: Observe.enum(status, DELIVERY_STATUSES, 'delivery status'), attempts: Integer(attempts))
        end

        # @return [Hash] the serde shape
        def to_h = { 'idempotency_key' => idempotency_key, 'status' => status.to_s, 'attempts' => attempts }
      end

      # Per-exporter delivery records, keyed by event id: data only, so it
      # can be persisted and reloaded to resume without re-sending. The Rust
      # +DeliveryState+. Thread-safe.
      class DeliveryState
        # @param records [Hash{String => DeliveryRecord}]
        def initialize(records = {})
          @records = records.dup
          @lock = Mutex.new
        end

        # @param hash [Hash] the serde shape
        # @return [DeliveryState]
        def self.from_h(hash)
          records = (Observe.fetch(hash, :records) || {}).to_h do |id, r|
            r = r.transform_keys(&:to_s)
            [id.to_s, DeliveryRecord.new(idempotency_key: r['idempotency_key'], status: r['status'],
                                         attempts: r['attempts'] || 0)]
          end
          new(records)
        end

        # @return [Hash{String => DeliveryRecord}] a copy
        def records = @lock.synchronize { @records.dup }

        # @return [Hash] the serde shape, ids sorted
        def to_h = { 'records' => records.sort.to_h { |id, r| [id, r.to_h] } }

        def to_json(*) = to_h.to_json(*)

        def ==(other) = other.is_a?(DeliveryState) && to_h == other.to_h

        # @return [Boolean] whether +id+ was already delivered
        def delivered?(id) = @lock.synchronize { @records[id.to_s]&.status == :delivered }

        # Counts an attempt for +id+.
        def attempt(id)
          @lock.synchronize do
            r = @records[id.to_s] || DeliveryRecord.new(idempotency_key: id, status: :pending)
            @records[id.to_s] = r.with(attempts: r.attempts + 1)
          end
          self
        end

        # Records the outcome of +delivery+.
        def settle(delivery)
          status = delivery.delivered? ? :delivered : :dropped
          @lock.synchronize do
            r = @records[delivery.id] || DeliveryRecord.new(idempotency_key: delivery.id, status: status)
            @records[delivery.id] = r.with(status: status)
          end
          self
        end

        # Splits +batch+ into what still needs sending and the deliveries of
        # the ids already delivered.
        #
        # @return [Array(ExportBatch, Array<Delivery>)]
        def pending(batch)
          done = batch.events.select { |e| delivered?(e.id) }.map { |e| Delivery.delivered(e.id) }
          [batch.select_events { |e| !delivered?(e.id) }, done]
        end
      end

      # Wraps events that have already been through a redactor.
      #
      # @api private
      # @param events [Array<TraceEvent>]
      # @return [ExportBatch]
      def self.redacted_batch(events) = ExportBatch.send(:redacted, events)

      # Puts deliveries back in batch order.
      #
      # @api private
      def self.in_order(batch, deliveries)
        pos = batch.ids.each_with_index.to_h
        deliveries.sort_by.with_index { |d, i| [pos.fetch(d.id, batch.size), i] }
      end

      # A destination for trace events. An exporter is any object with:
      #
      # - +name+: a short name for reports;
      # - +render(batch)+: the payload it would write or send, built
      #   locally, with no I/O (it may raise when the batch cannot be
      #   encoded), so {Shadow} can compare two mappings;
      # - +export(batch)+: writes or sends it, and returns one {Delivery} per
      #   event in batch order. It must not raise: every problem is a dropped
      #   delivery for the events it affected.
      #
      # Including this module gives {#export_safely}, which {ExportHub} uses
      # for any exporter, so one that does raise drops its batch instead of
      # failing the run.
      module Exporter
        # Runs +exporter.export(batch)+; an exception drops every event.
        #
        # @return [Array<Delivery>]
        def self.export_safely(exporter, batch)
          exporter.export(batch)
        rescue StandardError => e
          batch.ids.map { |id| Delivery.dropped(id, DropReason.io("#{exporter.class}: #{e.class}")) }
        end
      end

      # Several exporters fed the same batches.
      #
      # @example
      #   memory = Cosmos::Llm::Observe::MemoryExporter.new
      #   hub = Cosmos::Llm::Observe::ExportHub.new.with(memory)
      #   hub.record_feedback(Cosmos::Llm::Observe::Feedback.thumbs('run-1', true))
      #   memory.events.first.event_type # => "score"
      class ExportHub
        def initialize
          @exporters = []
        end

        # @return [Array<Object>] the exporters
        attr_reader :exporters

        # Adds an exporter.
        #
        # @return [self]
        def with(exporter)
          @exporters << exporter
          self
        end

        # Sends +batch+ through every exporter.
        #
        # @return [Array(String, Array<Delivery>)] each exporter's name and deliveries
        def export(batch)
          @exporters.map { |e| [e.name, Exporter.export_safely(e, batch)] }
        end

        # Sends a feedback score through every exporter.
        #
        # @param feedback [Feedback]
        # @param redactor [Redactor]
        def record_feedback(feedback, redactor = Redactor.builtin) = export(feedback.to_batch(redactor))

        # Exports the instrumentation bus's events for run +run_id+ as they
        # arrive ({BusTrace}). The bus carries no content, and its events
        # are masked anyway.
        #
        # @param source [#subscribe] +Cosmos::Llm+ or an instrumenter
        # @return [Object] the subscription handle, for +source.unsubscribe+
        def subscribe(source, run_id:, pattern: nil, redactor: Redactor.builtin)
          trace = BusTrace.new(run_id, redactor: redactor)
          source.subscribe(pattern) { |event| export(trace.batch(event)) }
        end
      end

      # Lowers instrumentation bus events ({Cosmos::Llm::Instrumentation}
      # +Event+s) into trace events for one run: a Ruby-only source, since
      # Rust has no such bus. Ids follow the recipe with purpose +bus+:
      # +event_id("bus", name, "{run_id}/{seq}")+.
      class BusTrace
        def initialize(run_id, redactor: Redactor.builtin)
          @run_id = run_id.to_s
          @redactor = redactor
          @seq = 0
          @lock = Mutex.new
        end

        # @param event [#name, #to_h] a bus event
        # @return [ExportBatch]
        def batch(event)
          h = event.to_h.transform_keys(&:to_s)
          name = h['name'].to_s
          seq = @lock.synchronize { (@seq += 1) - 1 }
          kind, observation = observation(name, h['payload'] || {})
          trace = TraceEvent.new(id: Observe.event_id('bus', name, "#{@run_id}/#{seq}"), run_id: @run_id, seq: seq,
                                 kind: kind, observation_id: observation, event_type: name,
                                 body: Observe.plain_json(h.slice('payload', 'context')),
                                 timestamp_ms: h['timestamp_ms'])
          ExportBatch.masked(@redactor, [trace]).first
        end

        private

        def observation(name, payload)
          case name
          when 'tool_call' then [:tool, "#{@run_id}/tool/#{Observe.fetch(payload, :call_id)}"]
          when 'request', 'usage' then [:model_call, @run_id]
          else [:task_run, @run_id]
          end
        end
      end
    end
  end
end
