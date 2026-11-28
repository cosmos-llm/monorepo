# frozen_string_literal: true

module Cosmos
  module Llm
    # Trace export. See {Cosmos::Llm::Observe}.
    module Observe
      # The network-free half of a Langfuse exporter: the ingestion payload,
      # how to read the response, and when to retry. A port of the Rust
      # +export::langfuse+.
      #
      # No HTTP client is bundled. {Exporter} sends through a transport the
      # host provides: any object with +post_json(path, body)+ that returns
      # a {Response} (or anything with +status+ and +body+) and raises when no
      # response arrived. A few lines over +Net::HTTP+, with the project's
      # keys as basic auth, are enough; every rule here is tested offline.
      #
      # - Retry only on 429 and 5xx; any other failure status drops the
      #   batch.
      # - A 207 is a success at the HTTP level but may carry per-event
      #   errors: each listed id is dropped and the rest are delivered.
      # - A transport error drops the batch and is not retried here, since
      #   whether the request arrived is unknown. Ids are stable, so the host
      #   may safely export again later.
      #
      # The mapping (+event-create+ per trace event, +score-create+ per
      # feedback score) is a starting point; check it against a Langfuse
      # project before relying on it, ideally behind a {Shadow} in dual mode.
      module Langfuse
        # The ingestion endpoint, relative to the Langfuse host.
        INGESTION_PATH = '/api/public/ingestion'

        # A response from the transport: the status and the body parsed as
        # JSON (nil when empty or not JSON).
        Response = Data.define(:status, :body)

        # What one attempt's response means: settled with one delivery per
        # event, or a retryable +retry_status+.
        Attempt = Data.define(:deliveries, :retry_status) do
          def self.done(deliveries) = new(deliveries: deliveries, retry_status: nil)
          def self.retry(status) = new(deliveries: nil, retry_status: status)

          def retry? = !retry_status.nil?
        end

        # @param status [Integer]
        # @return [Boolean] whether a status is worth another attempt: 429 or 5xx
        def self.retryable?(status) = status == 429 || (500..599).cover?(status)

        # @param millis [Integer] Unix milliseconds
        # @return [String] an RFC 3339 UTC timestamp with milliseconds
        def self.iso8601(millis)
          Time.at(millis / 1000, millis % 1000, :millisecond).utc.strftime('%Y-%m-%dT%H:%M:%S.%LZ')
        end

        # The ingestion request body for +batch+, keys sorted as the Rust
        # +json!+ value serializes.
        #
        # @param batch [ExportBatch]
        # @return [Hash]
        def self.ingestion_body(batch) = Observe.sorted_json({ 'batch' => batch.map { |e| item(e) } })

        # @api private
        def self.item(event)
          item = { 'id' => event.id }
          item['timestamp'] = iso8601(event.timestamp_ms) if event.timestamp_ms
          if event.event_type == 'score'
            item.merge('type' => 'score-create', 'body' => score_body(event))
          else
            item.merge('type' => 'event-create', 'body' => event_body(event))
          end
        end

        # @api private
        def self.score_body(event)
          body = { 'id' => event.id, 'traceId' => event.run_id, 'name' => event.body.fetch('name', USER_RATING),
                   'value' => event.body['value'] }
          body['comment'] = event.body['reason'] unless event.body['reason'].nil?
          body
        end

        # @api private
        def self.event_body(event)
          { 'id' => event.id, 'traceId' => event.run_id, 'name' => event.event_type, 'input' => event.body,
            'metadata' => { 'kind' => event.kind.to_s, 'observationId' => event.observation_id, 'seq' => event.seq } }
        end

        # Reads one ingestion response for +batch+.
        #
        # @param status [Integer]
        # @param body [Object] the parsed JSON body
        # @param batch [ExportBatch]
        # @return [Attempt]
        def self.interpret(status, body, batch)
          return Attempt.retry(status) if retryable?(status)
          return Attempt.done(multi_status(body, batch)) if status == 207
          return Attempt.done(batch.ids.map { |id| Delivery.delivered(id) }) if (200..299).cover?(status)

          message = body.is_a?(Hash) && body['message'].is_a?(String) ? body['message'] : JSON.generate(body)
          Attempt.done(batch.ids.map { |id| Delivery.dropped(id, DropReason.rejected(message, status: status)) })
        end

        # @api private
        def self.multi_status(body, batch)
          errors = (body.is_a?(Hash) && body['errors'].is_a?(Array) ? body['errors'] : []).filter_map do |e|
            next unless e.is_a?(Hash) && e['id'].is_a?(String)

            [e['id'], e['status'].is_a?(Integer) && e['status'] >= 0 ? e['status'] : nil, error_message(e)]
          end
          batch.ids.map do |id|
            _, status, message = errors.find { |eid, *| eid == id }
            message ? Delivery.dropped(id, DropReason.rejected(message, status: status)) : Delivery.delivered(id)
          end
        end

        # @api private
        def self.error_message(error)
          message = error.key?('message') ? error['message'] : error['error']
          return '' if message.nil? && !error.key?('message') && !error.key?('error')

          message.is_a?(String) ? message : JSON.generate(message)
        end

        # Sends batches to Langfuse's ingestion API through a host transport.
        class Exporter
          # @return [DeliveryState]
          attr_reader :state

          # @return [#post_json]
          attr_reader :transport

          # @param transport [#post_json]
          # @param max_attempts [Integer] per batch, at least 1
          # @param state [DeliveryState] saved records to resume from
          def initialize(transport, max_attempts: 3, state: DeliveryState.new)
            @transport = transport
            @max_attempts = [Integer(max_attempts), 1].max
            @state = state
          end

          # @return [String]
          def name = 'langfuse'

          # @return [Hash]
          def render(batch) = Langfuse.ingestion_body(batch)

          # @return [Array<Delivery>]
          def export(batch)
            todo, out = @state.pending(batch)
            unless todo.empty?
              sent = send_batch(todo)
              sent.each { |d| @state.settle(d) }
              out.concat(sent)
            end
            Observe.in_order(batch, out)
          end

          private

          def send_batch(batch)
            body = Langfuse.ingestion_body(batch)
            (1..).each do |attempts|
              batch.ids.each { |id| @state.attempt(id) }
              response = post(body, batch)
              return response if response.is_a?(Array)

              attempt = Langfuse.interpret(response.status, response.body, batch)
              return attempt.deliveries unless attempt.retry?
              return exhausted(batch, attempt.retry_status, attempts) if attempts >= @max_attempts
            end
          end

          def post(body, batch)
            @transport.post_json(INGESTION_PATH, body)
          rescue StandardError => e
            batch.ids.map { |id| Delivery.dropped(id, DropReason.transport(e.message)) }
          end

          def exhausted(batch, status, attempts)
            batch.ids.map { |id| Delivery.dropped(id, DropReason.retries_exhausted(status, attempts)) }
          end
        end
      end
    end
  end
end
