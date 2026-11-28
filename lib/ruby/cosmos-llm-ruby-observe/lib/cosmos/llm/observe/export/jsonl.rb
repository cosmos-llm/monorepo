# frozen_string_literal: true

module Cosmos
  module Llm
    # Trace export. See {Cosmos::Llm::Observe}.
    module Observe
      # Writes trace events as JSON lines to a file or any IO: one header
      # line, then one {TraceEvent} per line, byte for byte what the Rust
      # +JsonlExporter+ writes.
      #
      # The header goes before the first event, unless the file already had
      # content. An id this exporter already delivered is not written again.
      # A write error drops the events it affected and leaves the exporter
      # usable.
      #
      # @example
      #   out = Cosmos::Llm::Observe::JsonlExporter.new(StringIO.new)
      #   batch = Cosmos::Llm::Observe::Feedback.thumbs('run-1', false, 'wrong file').to_batch
      #   out.export(batch).first.delivered? # => true
      #   out.export(batch)                  # already delivered: not written twice
      #   out.io.string.lines.size           # => 2
      class JsonlExporter
        # The header line a trace JSONL file starts with, keys in a fixed order.
        HEADER = %({"type":"header","schema":"#{TRACE_SCHEMA}","v":#{TRACE_V}}).freeze

        # @return [#write] where lines go
        attr_reader :io

        # @return [String]
        attr_reader :name

        # @return [DeliveryState]
        attr_reader :state

        # @param io [#write, #flush]
        # @param name [String] the name in reports
        # @param state [DeliveryState] saved records to resume from
        # @param wrote_header [Boolean] whether +io+ already starts with one
        def initialize(io, name: 'jsonl', state: DeliveryState.new, wrote_header: false)
          @io = io
          @name = name
          @state = state
          @wrote_header = wrote_header
          @lock = Mutex.new
        end

        # Appends to the file at +path+, creating it. The header is written
        # only when the file is empty.
        #
        # @param path [String]
        # @return [JsonlExporter]
        # @raise [SystemCallError] when the file cannot be opened
        def self.append(path, **)
          file = File.open(path, 'a') # rubocop:disable Style/FileOpen -- the exporter owns it; see #close
          new(file, wrote_header: file.size.positive?, **)
        end

        # @param batch [ExportBatch]
        # @return [Array<Hash>] the events' serde shapes
        def render(batch) = batch.to_a_h

        # @param batch [ExportBatch]
        # @return [Array<Delivery>] one per event, in batch order
        def export(batch)
          @lock.synchronize do
            todo, out = @state.pending(batch)
            todo.each do |event|
              delivery = write(event)
              @state.settle(delivery)
              out << delivery
            end
            flush(todo, out)
            Observe.in_order(batch, out)
          end
        end

        # Closes the IO.
        def close = @io.close

        private

        def write(event)
          @state.attempt(event.id)
          line = JSON.generate(event.to_h)
          write_line(HEADER) unless @wrote_header
          @wrote_header = true
          write_line(line)
          Delivery.delivered(event.id)
        rescue JSON::GeneratorError => e
          Delivery.dropped(event.id, DropReason.encode(e.message))
        rescue IOError, SystemCallError => e
          Delivery.dropped(event.id, DropReason.io(e.message))
        end

        def write_line(line) = @io.write("#{line}\n")

        # Nothing is known to have reached the file when the flush fails.
        def flush(todo, out)
          @io.flush if @io.respond_to?(:flush)
        rescue IOError, SystemCallError => e
          written = todo.ids
          out.map! do |d|
            next d unless d.delivered? && written.include?(d.id)

            Delivery.dropped(d.id, DropReason.io(e.message)).tap { |dropped| @state.settle(dropped) }
          end
        end
      end
    end
  end
end
