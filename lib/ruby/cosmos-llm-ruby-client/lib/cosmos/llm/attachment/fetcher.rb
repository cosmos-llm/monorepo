# frozen_string_literal: true

require 'faraday'
require 'uri'
require 'cosmos/llm/egress'
require 'cosmos/llm/transport'

module Cosmos
  module Llm
    class Attachment
      # Downloads an attachment URL for a provider that cannot fetch it
      # itself, or whose type its name does not tell.
      #
      # Every URL, each redirect included, is checked against the egress
      # policy first ({Egress::Policy#check_fetch}, route +:attachment+), so
      # a client limited to an allowlist fetches only from it. Only +http+
      # and +https+ are fetched; the body is capped at {#max_bytes}.
      #
      # A {Client} builds one with its own policy and timeouts
      # ({Client#attachment_fetcher}) and hands it to its provider.
      #
      # @example
      #   fetcher = Cosmos::Llm::Attachment::Fetcher.new(policy: policy)
      #   fetcher.call('https://cdn.example.com/a.png') # => Attachment (bytes, image/png)
      class Fetcher
        # The largest body fetched by default: 20 MiB, which is about what
        # the providers take inline.
        MAX_BYTES = 20 * 1024 * 1024

        # Redirects followed before giving up.
        MAX_REDIRECTS = 5

        # @return [Integer]
        attr_reader :max_bytes

        # @param policy [Egress::Policy, Array<Egress::Policy>, #call, nil]
        #   the egress policy (or several, all of which must allow a URL),
        #   or a callable returning them (so a client's later
        #   +with_egress_policy+ applies); nil allows everything
        # @param timeout [Numeric, #call, nil] seconds, or a callable
        #   returning them; defaults to the configured transport timeout
        # @param max_bytes [Integer]
        # @param connection [#call, nil] +(url) -> Faraday::Connection+, for tests
        def initialize(policy: nil, timeout: nil, max_bytes: MAX_BYTES, connection: nil)
          @policy = policy
          @timeout = timeout
          @max_bytes = max_bytes
          @connection = connection
        end

        # @param url [String]
        # @return [Attachment] the bytes, with the reply's +Content-Type+
        #   (or the detected type) and the URL's file name
        # @raise [Egress::DeniedError] when the policy refuses a URL
        # @raise [AttachmentError] for a failed or oversized fetch
        def call(url)
          current = url.to_s
          (MAX_REDIRECTS + 1).times do
            response = get(current)
            if [301, 302, 303, 307, 308].include?(response.status) && response.headers['location']
              current = URI.join(current, response.headers['location']).to_s
              next
            end
            return attachment(current, response)
          end
          raise AttachmentError, "too many redirects fetching #{url}"
        end

        private

        def policy = @policy.respond_to?(:call) ? @policy.call : @policy

        def get(url)
          uri = URI.parse(url)
          raise AttachmentError, "only http and https attachments are fetched, not #{url}" unless uri.is_a?(URI::HTTP)

          Array(policy).each { |p| Egress.check_fetch!(p, url) }
          response = connection(url).get(url)
          check_size!(url, response.headers['content-length'].to_i)
          response
        rescue URI::InvalidURIError
          raise AttachmentError, "not a URL: #{url}"
        rescue Faraday::Error => e
          raise AttachmentError, "fetching #{url} failed: #{e.class}: #{e.message}"
        end

        def attachment(url, response)
          unless (200..299).cover?(response.status)
            raise AttachmentError, "fetching #{url} failed: HTTP #{response.status}"
          end

          body = response.body.to_s.b
          check_size!(url, body.bytesize)
          name = File.basename(URI.parse(url).path.to_s)
          name = nil if name.empty? || name == '/'
          type = MimeType.normalize(response.headers['content-type'])
          type = MimeType.detect(body, filename: name) if type.nil? || type == MimeType::BINARY
          Attachment.new(data: body, mime_type: type, filename: name)
        end

        def check_size!(url, size)
          return if size <= @max_bytes

          raise AttachmentError, "#{url} is #{size} bytes, over the #{@max_bytes}-byte attachment limit"
        end

        def connection(url)
          return @connection.call(url) if @connection

          timeout = (@timeout.respond_to?(:call) ? @timeout.call : @timeout) ||
                    Cosmos::Llm.current_configuration.transport.timeout
          Faraday.new(request: { timeout: timeout }.compact) { |f| f.adapter Faraday.default_adapter }
        end
      end
    end
  end
end
