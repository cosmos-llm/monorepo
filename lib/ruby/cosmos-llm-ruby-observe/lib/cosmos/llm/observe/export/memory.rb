# frozen_string_literal: true

module Cosmos
  module Llm
    # Trace export. See {Cosmos::Llm::Observe}.
    module Observe
      # Keeps delivered events in memory, for tests and in-process
      # consumers. Like a store that deduplicates on id, it keeps one copy of
      # each id. Thread-safe. The Rust +MemoryExporter+.
      #
      # @example
      #   memory = Cosmos::Llm::Observe::MemoryExporter.new
      #   batch = Cosmos::Llm::Observe::Feedback.thumbs('run-1', true).to_batch
      #   2.times { memory.export(batch) }
      #   memory.events.size  # => 1
      #   memory.export_calls # => 2
      class MemoryExporter
        # @return [String]
        attr_reader :name

        def initialize(name: 'memory')
          @name = name
          @events = []
          @state = DeliveryState.new
          @exports = 0
          @lock = Mutex.new
        end

        # @return [Array<TraceEvent>] every event delivered, in order
        def events = @lock.synchronize { @events.dup }

        # @return [Integer] how many times {#export} was called
        def export_calls = @lock.synchronize { @exports }

        # @return [DeliveryState]
        attr_reader :state

        # @return [Array<Hash>]
        def render(batch) = batch.to_a_h

        # @return [Array<Delivery>]
        def export(batch)
          @lock.synchronize do
            @exports += 1
            batch.map do |e|
              delivery = Delivery.delivered(e.id)
              unless @state.delivered?(e.id)
                @state.attempt(e.id)
                @events << e
                @state.settle(delivery)
              end
              delivery
            end
          end
        end
      end
    end
  end
end
