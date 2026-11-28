# frozen_string_literal: true

require 'json'

require_relative 'data_files'

module Cosmos
  module Llm
    # Failure categories, and the shared table that reads them out of
    # provider error text.
    #
    # An error class already says what one HTTP response meant. For
    # classifying a whole run two things are missing:
    #
    # - A **category** that is plain data. {CATEGORIES} has one value per error
    #   class a caller can act on, plus a few (+:empty_output+, +:tool_error+,
    #   ...) that only show up at the run level. The names are the Rust
    #   +FailureCategory+ serde names.
    # - A **text fallback** for errors whose class says little: a generic
    #   {APIError}, an OpenAI-compatible local server that reports a context
    #   overflow as a plain 400, or an error string with no error object at
    #   all. {PatternMatcher} runs the provider error pattern table over it.
    #
    # The table belongs to the Rust crate +cosmos-llm-rust+
    # (+data/provider_error_patterns.json+, {PATTERNS_PATH}); this module reads
    # that file in place in a checkout of the repository, and the copy a
    # packaged gem ships otherwise ({DataFiles}), so both clients classify
    # alike. Patterns are compiled
    # under +(?u)+ and case-insensitively, so +\s+, +\d+, +\w+ and +\b+ are
    # Unicode-aware as in Rust's +regex+ crate.
    #
    # {classify_error} is what a caller uses on an error alone: the class
    # decides when it is specific, and the table refines the generic ones.
    #
    # @example
    #   err = Cosmos::Llm::InvalidRequestError.new('400 Error: n_keep >= n_ctx')
    #   Cosmos::Llm::Failure.classify_error(err).category # => :context_length
    #   Cosmos::Llm::Failure.classify_text('checking quota') # => nil
    module Failure # rubocop:disable Metrics/ModuleLength
      # The Rust crate that owns the pattern table.
      RUST_CRATE_DIR = DataFiles::RUST_CRATE_DIR

      # The provider error pattern table: the canonical file in the Rust
      # crate, else the gem's copy.
      PATTERNS_PATH = DataFiles.path('provider_error_patterns.json')

      # Every failure category, as in the Rust +FailureCategory+.
      CATEGORIES = %i[
        context_length model_not_found content_filtered invalid_request authentication insufficient_quota
        rate_limit server empty_output timeout network tool_error resource_not_found invalid_response
        streaming configuration cancelled aborted limit_reached output_rejected output_contract api
        unknown
      ].freeze

      # Error class name → the Rust +CosmosError+ variant name it stands for.
      # Looked up along the ancestors, so subclasses inherit their parent's.
      VARIANTS = {
        'Cosmos::Llm::APIError' => 'api',
        'Cosmos::Llm::RateLimitError' => 'rate_limit',
        'Cosmos::Llm::AuthenticationError' => 'authentication',
        'Cosmos::Llm::InvalidRequestError' => 'invalid_request',
        'Cosmos::Llm::ContextLengthExceededError' => 'context_length',
        'Cosmos::Llm::ContentFilterError' => 'content_filtered',
        'Cosmos::Llm::UnsupportedOperationError' => 'unsupported_operation',
        'Cosmos::Llm::UnsupportedAttachmentError' => 'unsupported_attachment',
        'Cosmos::Llm::ResourceNotFoundError' => 'resource_not_found',
        'Cosmos::Llm::TimeoutError' => 'timeout',
        'Cosmos::Llm::ServerError' => 'server',
        'Cosmos::Llm::UnsupportedProviderError' => 'unsupported_provider',
        'Cosmos::Llm::ConfigurationError' => 'configuration',
        'Cosmos::Llm::ModelNotFoundError' => 'model_not_found',
        'Cosmos::Llm::InsufficientQuotaError' => 'insufficient_quota',
        'Cosmos::Llm::InvalidResponseError' => 'invalid_response',
        'Cosmos::Llm::NetworkError' => 'network',
        'Cosmos::Llm::StreamingError' => 'streaming',
        'Cosmos::Llm::Egress::DeniedError' => 'egress_denied',
        'Cosmos::Llm::HistoryError' => 'invalid_request',
        'Cosmos::Llm::ToolRoundLimitError' => 'limit_reached',
        'Cosmos::Llm::InvalidToolChoiceError' => 'invalid_request',
        'Cosmos::Llm::AttachmentError' => 'attachment',
        'Cosmos::Llm::CancelledError' => 'cancelled',
        'Cosmos::Llm::Error' => 'api',
        # Ruby only: another local error (a tool waiting for input, ...).
        'Cosmos::Llm::LocalError' => 'local',
        'JSON::ParserError' => 'json',
        # Transport errors that escape the client unwrapped, as Rust's `Http`.
        'Timeout::Error' => 'http',
        'Faraday::TimeoutError' => 'http',
        'Faraday::ConnectionFailed' => 'http',
        'SocketError' => 'http',
        'SystemCallError' => 'http',
        'IOError' => 'http',
        'EOFError' => 'http'
      }.freeze

      # Variant → category, for the variants whose category is fixed.
      VARIANT_CATEGORIES = {
        'unsupported_provider' => :configuration, 'egress_denied' => :configuration,
        'unsupported_operation' => :invalid_request, 'unsupported_attachment' => :invalid_request,
        'attachment' => :invalid_request, 'local' => :unknown,
        'json' => :invalid_response, 'exception' => :unknown
      }.freeze

      # Variants a retry may fix, as Rust's +CosmosError::is_retryable+.
      RETRYABLE_VARIANTS = %w[rate_limit timeout server network http].freeze

      # Which categories the table may refine a generic variant to. A
      # specific variant is never overridden by text.
      REFINABLE = {
        'api' => :all, 'streaming' => :all, 'exception' => :all,
        'invalid_request' => %i[context_length model_not_found content_filtered authentication insufficient_quota],
        'resource_not_found' => %i[model_not_found],
        'server' => %i[context_length]
      }.freeze

      # Transport error classes that mean a timeout.
      TIMEOUT_CLASSES = %w[Timeout::Error Faraday::TimeoutError].freeze

      # Reads +key+ from a hash with string or symbol keys.
      # @api private
      def self.fetch(hash, key)
        hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym]
      end

      # Coerces a category from a symbol or string.
      #
      # @param value [Symbol, String]
      # @return [Symbol] one of {CATEGORIES}
      # @raise [ArgumentError] for anything else
      def self.category(value)
        sym = value.to_sym
        return sym if CATEGORIES.include?(sym)

        raise ArgumentError, "unknown failure category #{value.inspect}"
      end

      # One row of the pattern table: plain data, the serde shape of the Rust
      # +ErrorPatternRule+.
      PatternRule = Data.define(:id, :category, :patterns, :unless, :examples, :counter_examples) do
        # The optional lists (+unless+, +examples+, +counter_examples+) default to empty.
        def initialize(id:, category:, patterns:, **lists)
          strings = ->(v) { (v || []).map(&:to_s).freeze }
          super(id: id.to_s.freeze, category: Failure.category(category), patterns: strings.call(patterns),
                unless: strings.call(lists[:unless]), examples: strings.call(lists[:examples]),
                counter_examples: strings.call(lists[:counter_examples]))
        end

        # @param hash [Hash] string or symbol keys
        # @return [PatternRule]
        def self.from_h(hash)
          new(**members.each_with_object({}) do |m, h|
            v = Failure.fetch(hash, m)
            h[m] = v unless v.nil?
          end)
        end

        # @return [Hash{String => Object}] the serde shape
        def to_h
          { 'id' => id, 'category' => category.to_s, 'patterns' => patterns, 'unless' => self.unless,
            'examples' => examples, 'counter_examples' => counter_examples }
        end
      end

      # The provider error pattern table: ordered rules, first match wins.
      PatternTable = Data.define(:version, :description, :rules) do
        def initialize(version:, rules:, description: '')
          super(version: Integer(version), description: description.to_s.freeze,
                rules: rules.map { |r| r.is_a?(PatternRule) ? r : PatternRule.from_h(r) }.freeze)
        end

        # @param hash [Hash]
        # @return [PatternTable]
        def self.from_h(hash)
          new(version: Failure.fetch(hash, :version), description: Failure.fetch(hash, :description) || '',
              rules: Failure.fetch(hash, :rules))
        end

        # @param path [String] a JSON table
        # @return [PatternTable]
        def self.load(path)
          from_h(JSON.parse(File.read(path, encoding: Encoding::UTF_8)))
        end

        # @return [PatternTable] the table the Rust crate ships ({PATTERNS_PATH})
        def self.builtin
          Failure.matcher.table
        end

        # @return [Hash] the serde shape
        def to_h
          { 'version' => version, 'description' => description, 'rules' => rules.map(&:to_h) }
        end
      end

      # A compiled {PatternTable}.
      class PatternMatcher
        # @return [PatternTable]
        attr_reader :table

        # @param table [PatternTable]
        # @raise [ConfigurationError] naming the rule whose pattern does not compile
        def initialize(table)
          @table = table
          @compiled = table.rules.map { |rule| [compile(rule, rule.patterns), compile(rule, rule.unless)] }
        end

        # The first rule that matches +text+.
        #
        # @param text [String]
        # @return [PatternRule, nil]
        def classify(text)
          text = text.to_s
          index = @compiled.index do |patterns, vetoes|
            patterns.any? { |re| re.match?(text) } && vetoes.none? { |re| re.match?(text) }
          end
          index && @table.rules[index]
        end

        private

        def compile(rule, patterns)
          patterns.map { |p| Regexp.new("(?u)#{p}", Regexp::IGNORECASE) }
        rescue RegexpError => e
          raise ConfigurationError, "error pattern rule #{rule.id}: #{e.message}"
        end
      end

      # What {classify_error} concluded about one error: the category, and
      # the id of the pattern rule that decided it when the class alone did
      # not.
      ErrorClass = Data.define(:category, :rule)

      @mutex = Mutex.new

      # The matcher for the built-in table, compiled once.
      #
      # @return [PatternMatcher]
      def self.matcher
        @matcher || @mutex.synchronize { @matcher ||= PatternMatcher.new(PatternTable.load(PATTERNS_PATH)) }
      end

      # Runs the built-in table over +text+.
      #
      # @param text [String]
      # @return [PatternRule, nil]
      # @example
      #   Failure.classify_text('Your credit balance is too low').category # => :insufficient_quota
      def self.classify_text(text)
        matcher.classify(text)
      end

      # The Rust +CosmosError+ variant name +error+ stands for: +"rate_limit"+
      # for a {RateLimitError}, +"http"+ for an unwrapped transport error,
      # +"exception"+ for anything else (Ruby only).
      #
      # @param error [Exception]
      # @return [String]
      def self.variant_name(error) = class_variant(error.class)

      # The variant name an error class stands for; see {variant_name}.
      #
      # @param klass [Class]
      # @return [String]
      def self.class_variant(klass)
        klass.ancestors.each do |ancestor|
          name = ancestor.name
          return VARIANTS[name] if name && VARIANTS.key?(name)
        end
        'exception'
      end

      # The error class raised for each category the pattern table can
      # refine a generic error to. Names, resolved when first used.
      CATEGORY_CLASSES = {
        context_length: 'ContextLengthExceededError', model_not_found: 'ModelNotFoundError',
        content_filtered: 'ContentFilterError', invalid_request: 'InvalidRequestError',
        authentication: 'AuthenticationError', insufficient_quota: 'InsufficientQuotaError',
        rate_limit: 'RateLimitError', server: 'ServerError', timeout: 'TimeoutError', network: 'NetworkError',
        resource_not_found: 'ResourceNotFoundError', invalid_response: 'InvalidResponseError',
        streaming: 'StreamingError', api: 'APIError'
      }.freeze

      # The class to raise for a provider error whose status or code chose
      # +klass+ and whose text is +text+: +klass+ itself, unless it is a
      # generic class the pattern table may refine ({REFINABLE}) and the
      # table finds a more specific category in the text. This is the rule
      # {classify_error} applies, so an error raised with the class this
      # returns classifies to that class's own category.
      #
      # @param klass [Class<Error>]
      # @param text [String, nil]
      # @return [Class<Error>]
      # @example
      #   Failure.refined_class(InvalidRequestError, '400 Error: prompt is too long') # => ContextLengthExceededError
      def self.refined_class(klass, text)
        allowed = REFINABLE[class_variant(klass)]
        rule = allowed && classify_text(text)
        return klass unless rule && (allowed == :all || allowed.include?(rule.category))

        target = category_class(rule.category)
        target.nil? || klass.ancestors.include?(target) ? klass : target
      end

      # @param category [Symbol]
      # @return [Class<Error>, nil] the class {CATEGORY_CLASSES} names
      def self.category_class(category)
        name = CATEGORY_CLASSES[category]
        name && Llm.const_get(name)
      end

      # The category +error+'s class stands for, without reading its message.
      #
      # @param error [Exception]
      # @return [Symbol]
      def self.error_category(error)
        variant = variant_name(error)
        return VARIANT_CATEGORIES.fetch(variant) if VARIANT_CATEGORIES.key?(variant)
        return timeout?(error) ? :timeout : :network if variant == 'http'

        variant.to_sym
      end

      # Whether trying again could succeed, from the class alone.
      #
      # @param error [Exception]
      # @return [Boolean]
      def self.retryable?(error)
        RETRYABLE_VARIANTS.include?(variant_name(error))
      end

      # The HTTP status a {ServerError} carries: its +status+ when it has one,
      # else the code at the front of the client's +"<status> Error: ..."+
      # message. Other errors stand for their status already, as in Rust.
      #
      # @param error [Exception]
      # @return [Integer, nil]
      def self.http_status(error)
        return nil unless variant_name(error) == 'server'
        return error.status if error.respond_to?(:status) && error.status.is_a?(Integer)

        error.message[/\A([1-5][0-9]{2}) Error:/, 1]&.to_i
      end

      # The delay the provider asked for, in milliseconds, when the error
      # carries one (a +retry_after+ in seconds).
      #
      # @param error [Exception]
      # @return [Integer, nil]
      def self.retry_after_ms(error)
        return nil unless error.respond_to?(:retry_after)

        seconds = error.retry_after
        seconds.is_a?(Numeric) ? (seconds * 1000).round : nil
      end

      # Classifies one error: the class when it is specific, the pattern
      # table when the class is generic.
      #
      # A specific class ({RateLimitError}, {AuthenticationError}, ...) is
      # never overridden by text. A generic one may be refined, but only
      # towards categories it can plausibly hide ({REFINABLE}): a 400 that
      # merely mentions a timeout parameter stays a bad request.
      #
      # @param error [Exception]
      # @return [ErrorClass]
      def self.classify_error(error)
        structured = error_category(error)
        allowed = REFINABLE[variant_name(error)]
        rule = allowed && classify_text(error.message)
        if rule && rule.category != structured && (allowed == :all || allowed.include?(rule.category))
          ErrorClass.new(category: rule.category, rule: rule.id)
        else
          ErrorClass.new(category: structured, rule: nil)
        end
      end

      # @api private
      def self.timeout?(error)
        error.class.ancestors.any? { |k| TIMEOUT_CLASSES.include?(k.name) }
      end
      private_class_method :timeout?
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
