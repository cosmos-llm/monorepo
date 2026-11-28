# frozen_string_literal: true

require 'json'
require 'logger'

module Cosmos
  module Llm
    # Logging for the instrumentation bus. See {Cosmos::Llm::Instrumentation}.
    module Instrumentation
      # Log levels, lowest first, as +config.log_level+ takes them.
      LOG_LEVELS = %i[debug info warn error].freeze

      # The placeholder for a credential found in a logged body or URL.
      CREDENTIAL_PLACEHOLDER = '[REDACTED:credential]'

      # Header names whose values are credentials (lowercase), plus any
      # header or JSON key matching {SECRET_KEY}.
      CREDENTIAL_HEADERS = %w[authorization proxy-authorization x-api-key api-key x-goog-api-key].freeze

      # Keys, in headers, JSON bodies and query strings, whose values are
      # never logged.
      SECRET_KEY = /\A(?:x-)?(?:api[_-]?key|key|(?:access|auth|bearer|refresh|session)[_-]?token|
                     (?:client[_-]?)?secret|password|authorization|credentials?)\z/ix

      # Writes one line per event to +config.logger+.
      #
      # Lines are +cosmos-llm <name> key=value ...+ with the payload's
      # metadata (never content: the payloads hold none). +request+ and
      # +chat+ log at +info+, or +warn+ when they failed; +retry_decided+ and
      # +tool_calls_capped+ at +warn+; +usage+, +tool_call+,
      # +context_trimmed+ and +prompt_digest+ at +debug+.
      #
      # @api private
      module Log
        module_function

        # @param event [Event]
        def event(event)
          level = level_for(event)
          return unless Instrumentation.log?(level)

          fields = event.context.merge(event.payload.to_h)
          fields = fields.merge(fields.delete('usage') || {}) if event.name == 'usage'
          Instrumentation.log(level, "cosmos-llm #{event.name} #{format_fields(fields)}".strip)
        end

        def level_for(event)
          case event.name
          when 'request', 'chat' then event.payload.status == :error ? :warn : :info
          when 'cancelled' then :info
          when 'retry_decided', 'fallback', 'tool_calls_capped' then :warn
          when 'mcp_server' then event.payload.status == :outage ? :warn : :info
          else :debug
          end
        end

        def format_fields(fields)
          fields.filter_map do |k, v|
            next if v.is_a?(Hash) || v.is_a?(Array)

            "#{k}=#{v}"
          end.join(' ')
        end
      end

      # Scrubs credentials from request and response bodies before they are
      # logged (+config.log_bodies+).
      #
      # - Every credential value from the request's headers (a bearer token
      #   without its +Bearer+ prefix, +x-api-key+, ...) and its query string
      #   is replaced wherever it appears, so a provider that echoes the key
      #   in an error message does not leak it.
      # - The value of any hash key matching {SECRET_KEY} is replaced.
      # - When +cosmos-llm-observe+ is loaded, every remaining string also
      #   goes through +Cosmos::Llm::Observe::Redactor.builtin+ (secret
      #   shapes, emails, card numbers).
      #
      # Headers themselves are never logged.
      class BodyFilter
        # @param headers [Hash] the request's headers
        # @param url [String, nil] the request's path or URL, for query secrets
        # @param redactor [#redact, nil] run over every string last; defaults
        #   to {Instrumentation.observe_redactor}
        def initialize(headers: {}, url: nil, redactor: Instrumentation.observe_redactor)
          @secrets = (header_secrets(headers) + query_secrets(url)).uniq.sort_by { |s| -s.length }
          @redactor = redactor
        end

        # @param value [Object] a JSON-like value or a String
        # @return [Object] a scrubbed copy
        def filter(value)
          case value
          when String then scrub(value)
          when Array then value.map { |v| filter(v) }
          when Hash then value.to_h { |k, v| [k, filter_entry(k, v)] }
          else value
          end
        end

        # @param url [String]
        # @return [String] +url+ with secret query values replaced
        def url(url)
          path, query = url.to_s.split('?', 2)
          return scrub(path) unless query

          pairs = query.split('&').map do |pair|
            key, = pair.split('=', 2)
            SECRET_KEY.match?(key.to_s) ? "#{key}=#{CREDENTIAL_PLACEHOLDER}" : scrub(pair)
          end
          "#{scrub(path)}?#{pairs.join('&')}"
        end

        private

        def filter_entry(key, value)
          SECRET_KEY.match?(key.to_s) && !value.is_a?(Hash) ? CREDENTIAL_PLACEHOLDER : filter(value)
        end

        def scrub(text)
          out = text.to_s.dup
          @secrets.each { |secret| out = out.gsub(secret, CREDENTIAL_PLACEHOLDER) }
          @redactor ? @redactor.redact(out).first : out
        end

        def header_secrets(headers)
          secrets = (headers || {}).filter_map do |name, value|
            key = name.to_s.downcase
            next unless CREDENTIAL_HEADERS.include?(key) || SECRET_KEY.match?(key)

            value.to_s.sub(/\A(?:Bearer|Basic|Token)\s+/i, '')
          end
          secrets.select { |s| s.length >= 4 }
        end

        def query_secrets(url)
          query = url.to_s.split('?', 2)[1]
          return [] unless query

          query.split('&').filter_map do |pair|
            key, value = pair.split('=', 2)
            value if SECRET_KEY.match?(key.to_s) && value.to_s.length >= 4
          end
        end
      end

      class << self
        # Logs a request or response body at +debug+ when +config.log_bodies+
        # is on, scrubbed by a {BodyFilter} built from the request.
        #
        # @param direction [Symbol] +:request+ or +:response+
        # @param url [String] the request path (query secrets are scrubbed)
        # @param headers [Hash] the request headers, never logged themselves
        # @param body [Object]
        # @param status [Integer, nil]
        # @return [void]
        def log_body(direction, url:, headers:, body:, status: nil)
          return unless log_bodies?

          filter = BodyFilter.new(headers: headers, url: url)
          scrubbed = filter.filter(body)
          text = scrubbed.is_a?(String) ? scrubbed : JSON.generate(scrubbed)
          line = ["cosmos-llm #{direction}", filter.url(url), status].compact.join(' ')
          log(:debug, "#{line} #{text}")
        rescue StandardError => e
          log(:warn, "cosmos-llm could not log a #{direction} body: #{e.class}")
        end

        # @return [Boolean] whether bodies are logged
        def log_bodies?
          config = configuration
          config.respond_to?(:log_bodies) && config.log_bodies && log?(:debug)
        end

        # @param level [Symbol]
        # @return [Boolean] whether a line at +level+ would be written
        def log?(level)
          logger = self.logger
          return false unless logger

          threshold = LOG_LEVELS.index(log_level) || 1
          LOG_LEVELS.index(level).to_i >= threshold
        end

        # @param level [Symbol]
        # @param message [String]
        def log(level, message)
          return unless log?(level)

          logger.public_send(level, message)
        end

        # @return [Logger, nil] +config.logger+
        def logger
          config = configuration
          config.respond_to?(:logger) ? config.logger : nil
        end

        # @return [Symbol] +config.log_level+, default +:info+
        def log_level
          config = configuration
          level = config.respond_to?(:log_level) ? config.log_level : nil
          (level || :info).to_sym
        end

        # @return [Object, nil] the Observe redactor, when that gem is loaded
        def observe_redactor
          return nil unless defined?(Cosmos::Llm::Observe::Redactor)

          Cosmos::Llm::Observe::Redactor.builtin
        end

        private

        def configuration
          Cosmos::Llm.respond_to?(:current_configuration) ? Cosmos::Llm.current_configuration : nil
        end
      end
    end
  end
end
