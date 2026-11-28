# frozen_string_literal: true

# Faraday-based HTTP client implementation for durable-llm.
# This encapsulates Faraday-specific code to make it easier to swap out
# the HTTP client library in variants (e.g., HTTParty, Net::HTTP).

require 'faraday'
require 'json'
require 'event_stream_parser'
require 'ostruct'
require 'cosmos/llm/transport'
require 'cosmos/llm/instrumentation'

module Cosmos
  module Llm
    # Faraday-based HTTP client that provides a common interface for HTTP operations.
    #
    # Every request runs under {Transport::Settings}: Faraday timeouts, and a
    # {Transport::Retrier} that retries timeouts, connection failures and
    # {Transport::RETRY_STATUSES}. A stream is never replayed once bytes of a
    # successful response have arrived.
    class HttpClient
      # The status, body and headers of one HTTP response.
      class Response
        # @return [Integer, nil]
        attr_reader :status
        # @return [Object] parsed JSON, or the raw body
        attr_reader :body
        # @return [Hash] response headers ({} when unknown)
        attr_reader :headers

        def initialize(faraday_response)
          @faraday_response = faraday_response
          @status = faraday_response.status
          @body = faraday_response.body
          @headers = (faraday_response.headers if faraday_response.respond_to?(:headers)) || {}
        end
      end

      # @return [String] the URL this client was built with; {Egress} checks it
      attr_reader :base_url

      # @return [Transport::Settings] timeouts and retry policy
      attr_reader :settings

      # @param url [String]
      # @param settings [Transport::Settings, Hash, nil] defaults to
      #   +Cosmos::Llm.configuration.transport+
      # @param retry_delay [#call, nil] +(headers, now) -> ms or nil+, the
      #   provider's reading of rate-limit headers
      # @param sleeper [#call, nil] see {Transport::Retrier}
      # @param clock [#call, nil]
      # @param random [#call, nil]
      def initialize(url:, settings: nil, retry_delay: nil, sleeper: nil, clock: nil, random: nil) # rubocop:disable Metrics/ParameterLists
        @base_url = url
        @settings = settings.nil? ? default_settings : Transport::Settings.coerce(settings)
        @retrier = build_retrier(retry_delay: retry_delay, sleeper: sleeper, clock: clock, random: random)
        @conn = Faraday.new(url: url, request: { timeout: @settings.timeout,
                                                 open_timeout: @settings.open_timeout }.compact) do |faraday|
          faraday.request :json
          faraday.response :json
          faraday.adapter Faraday.default_adapter
        end
      end

      # @param path [String]
      # @yield [Request] to set headers and body
      # @return [Response] the last attempt's response
      # @raise [Cosmos::Llm::TimeoutError, Cosmos::Llm::ConnectionError] when
      #   every attempt failed in transit
      # @note A POST that timed out after it was sent is not replayed: the
      #   provider may have run, and billed, it already. Connect failures and
      #   retryable statuses are still retried.
      def post(path)
        request = Request.new(@conn, path)
        yield request if block_given?

        Instrumentation.logged(path, request) do
          @retrier.run(idempotent: false) { Response.new(@conn.post(path) { |req| apply(req, request) }) }
        end
      end

      # Performs a POST request with streaming support for Server-Sent Events (SSE).
      #
      # This method handles streaming responses from APIs that use the SSE format,
      # parsing individual JSON events and calling the provided callback with each chunk.
      # It's designed to work with LLM streaming APIs like OpenAI and Anthropic.
      #
      # @param path [String] The API endpoint path (relative to base_url)
      # @yield [stream_request] Yields a StreamRequest object for fluent configuration
      # @yieldparam stream_request [StreamRequest] The stream request object to configure
      # @return [Response] The final HTTP response after streaming completes
      # @raise [NotImplementedError] If the HTTP client doesn't support streaming
      #
      # @example Fluent streaming interface
      #   client.post_stream('chat/completions') do |stream|
      #     stream.on_chunk { |chunk| puts chunk['choices'].first['delta']['content'] }
      #     stream.headers['Authorization'] = 'Bearer token'
      #     stream.body = { model: 'gpt-4', messages: [...], stream: true }
      #   end
      #
      # @note Uses fluent callback style with on_chunk method
      # @note Automatically filters out '[DONE]' sentinel values
      # @note Handles error responses (non-200 status codes) during streaming
      # @note Retried like {#post} only until bytes of a successful response
      #   arrive; after that a failure is raised, never replayed
      def post_stream(path)
        unless respond_to?(:streaming_supported?) ? streaming_supported? : true
          raise NotImplementedError, 'This HTTP client does not support streaming'
        end

        stream_request = StreamRequest.new(@conn, path)
        yield stream_request if block_given?

        Instrumentation.logged(path, stream_request, stream: true) { stream_with_retries(path, stream_request) }
      end

      # Checks if this HTTP client supports streaming
      #
      # @return [Boolean] true if streaming is supported
      def streaming_supported? = true

      # @param path [String]
      # @yield [Request] to set headers
      # @return [Response]
      def get(path)
        request = Request.new(@conn, path)
        yield request if block_given?

        @retrier.run { Response.new(@conn.get(path) { |req| apply(req, request, body: false) }) }
      end

      # A request being built: headers, body and Faraday options.
      class Request
        attr_accessor :headers, :body, :options

        def initialize(conn, path)
          @conn = conn
          @path = path
          @headers = {}
          @body = nil
          @options = RequestOptions.new(conn)
        end
      end

      # Fluent interface for streaming requests
      class StreamRequest < Request
        attr_reader :chunk_handler

        def initialize(conn, path)
          super
          @chunk_handler = nil
        end

        # Set the callback for processing stream chunks
        # @yield [chunk] Receives each parsed JSON chunk
        # @yieldparam chunk [Hash] The parsed JSON chunk
        # @return [self] Returns self for method chaining
        def on_chunk(&block)
          @chunk_handler = block
          self
        end
      end

      # Per-request options; only +on_data+ is used.
      class RequestOptions
        attr_accessor :on_data

        def initialize(conn)
          @conn = conn
          @on_data = nil
        end
      end

      private

      # A retrier for this connection that sends a +retry_decided+ event
      # per failed attempt.
      def build_retrier(**options)
        Transport::Retrier.new(@settings.retry_policy, **options).tap do |retrier|
          retrier.on_attempt = Instrumentation.retry_observer(@base_url)
        end
      end

      # Retries a stream only until bytes of a successful response arrive.
      def stream_with_retries(path, stream_request)
        started = false
        @retrier.run(-> { !started }) do
          stream_request.options.on_data = sse_handler(stream_request.chunk_handler) { started = true }
          stream_once(path, stream_request)
        end
      end

      def default_settings
        config = Cosmos::Llm.current_configuration if Cosmos::Llm.respond_to?(:current_configuration)
        config.respond_to?(:transport) ? config.transport : Transport::Settings.new
      end

      def apply(req, request, body: true, read_timeout: nil)
        request.headers.each { |k, v| req.headers[k] = v }
        req.body = request.body if body && request.body
        req.options.on_data = request.options.on_data if request.options.on_data
        req.options.read_timeout = read_timeout if read_timeout
      end

      # One streaming attempt. An HTTP error status becomes a {Response};
      # transport failures propagate to the retrier.
      def stream_once(path, stream_request)
        Response.new(@conn.post(path) do |req|
          apply(req, stream_request, read_timeout: @settings.stream_read_timeout)
        end)
      rescue *Transport::FARADAY_ERRORS
        raise
      rescue Faraday::ClientError, Faraday::ServerError => e
        status = e.response_status || status_for(e)
        Response.new(OpenStruct.new(status: status, body: e.response_body, headers: e.response_headers || {}))
      end

      # The status a Faraday error class stands for, when its response has none.
      ERROR_STATUSES = { Faraday::UnauthorizedError => 401, Faraday::TooManyRequestsError => 429 }.freeze
      private_constant :ERROR_STATUSES

      def status_for(error) = ERROR_STATUSES.find { |klass, _| error.is_a?(klass) }&.last

      # Parses SSE from a successful response and yields each JSON event to
      # +handler+. Calls +on_bytes+ when bytes of a successful response
      # arrive, which rules out replaying the request. A cancelled
      # {CancelToken} raises {CancelledError} here, which aborts the read.
      def sse_handler(handler, &on_bytes)
        parser = EventStreamParser::Parser.new
        proc do |chunk, _bytes, env|
          raise_for_status(env, chunk) if env && env.status != 200
          CancelToken.check!
          on_bytes.call
          parser.feed(chunk) { |_type, data| deliver(handler, data) }
        end
      end

      def raise_for_status(env, chunk)
        Faraday::Response::RaiseError.new.on_complete(env.merge(body: try_parse_json(chunk)))
      end

      def deliver(handler, data)
        return if data == '[DONE]'

        handler&.call(JSON.parse(data))
      rescue JSON::ParserError
        nil # skip a malformed event
      end

      # Attempts to parse a string as JSON, returning the string if parsing fails.
      #
      # This is used to provide better error messages when streaming requests fail,
      # ensuring error responses are parsed if possible but falling back to raw text.
      #
      # @param maybe_json [String] The string that might be JSON
      # @return [Hash, Array, String] The parsed JSON object or the original string
      def try_parse_json(maybe_json)
        JSON.parse(maybe_json)
      rescue JSON::ParserError
        maybe_json
      end
    end
  end
end
