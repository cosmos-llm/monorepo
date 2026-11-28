# frozen_string_literal: true

require 'cosmos/llm/errors'

module Cosmos
  module Llm
    # One provider's section of a {Configuration} (+config.openai+): the
    # options its provider class declares ({Provider.config_option}), and
    # nothing else. A typo raises:
    #
    #   config.openai.api_key = 'sk-...'   # fine
    #   config.openai.api_kye = 'sk-...'   # ConfigurationError
    #
    # Every provider has +api_key+ (a secret), +base_url+, +model+ (the
    # default chat model, also +default_model+) and +embedding_model+
    # (also +default_embedding_model+); some declare more (+organization+
    # on OpenAI, +resource_name+ and +api_version+ on Azure).
    #
    # {#inspect} masks secrets.
    class ProviderSettings
      # A declared option: its name, whether it is a secret (masked by
      # {#inspect}) and the other names it answers to.
      Option = Data.define(:name, :secret, :aliases) do
        def initialize(name:, secret: false, aliases: [])
          super(name: name.to_sym, secret: secret ? true : false, aliases: aliases.map(&:to_sym).freeze)
        end
      end

      # Options every provider has.
      BASE_OPTIONS = [
        Option.new(name: :api_key, secret: true),
        Option.new(name: :base_url),
        Option.new(name: :model, aliases: [:default_model]),
        Option.new(name: :embedding_model, aliases: [:default_embedding_model])
      ].freeze

      # @return [Symbol] the configuration key (+:openai+, +:azure_openai+)
      attr_reader :key

      # @param key [Symbol, String]
      # @param options [Array<Option>]
      # @param values [Hash] initial values, checked
      def initialize(key, options, values = {})
        @key = key.to_sym
        @options = options.to_h { |o| [o.name, o] }.freeze
        @names = @options.values.flat_map { |o| [[o.name, o.name], *o.aliases.map { |a| [a, o.name] }] }.to_h.freeze
        @values = {}
        merge!(values)
      end

      # @return [Array<Symbol>] the declared option names
      def option_names = @options.keys

      # @param name [Symbol, String]
      # @return [Boolean] whether +name+ (or an alias) is declared
      def option?(name) = @names.key?(name.to_sym)

      # @param name [Symbol, String] an option or alias
      # @return [Object, nil]
      # @raise [ConfigurationError] for an undeclared name
      def [](name) = @values[canonical(name)]

      # @param name [Symbol, String] an option or alias
      # @param value [Object] nil unsets it
      # @raise [ConfigurationError] for an undeclared name
      def []=(name, value)
        key = canonical(name)
        value.nil? ? @values.delete(key) : @values[key] = value
      end

      # Sets every pair of +hash+.
      #
      # @param hash [Hash, #to_h]
      # @param strict [Boolean] false skips undeclared names instead of
      #   raising, and returns them
      # @return [Array<Symbol>] the names skipped
      # @raise [ConfigurationError] for an undeclared name when strict
      def merge!(hash, strict: true)
        skipped = []
        hash.to_h.each do |name, value|
          next skipped << name.to_sym if !strict && !option?(name)

          self[name] = value
        end
        skipped
      end

      # @return [Hash{String => Object}] the values set, under their
      #   declared names
      def to_h = @values.to_h { |k, v| [k.to_s, v] }

      # @return [Boolean]
      def empty? = @values.empty?

      # @api private
      def initialize_copy(source)
        super
        @values = source.instance_variable_get(:@values).dup
      end

      # @return [String] with secrets masked
      def inspect
        shown = @values.map { |k, v| "#{k}=#{@options[k].secret ? ProviderSettings.mask(v) : v.inspect}" }
        "#<#{self.class.name} #{@key}#{shown.empty? ? '' : " #{shown.join(' ')}"}>"
      end
      alias to_s inspect

      # A secret as +"****"+ plus its last four characters when it is long
      # enough to keep them.
      #
      # @param value [Object]
      # @return [String]
      def self.mask(value)
        text = value.to_s
        text.length > 12 ? "\"****#{text[-4..]}\"" : '"****"'
      end

      def method_missing(name, *args)
        text = name.to_s
        setter = text.end_with?('=')
        option = text.chomp('=')
        return super unless args.size == (setter ? 1 : 0) && ProviderSettings.option_name?(option)

        setter ? (self[option] = args.first) : self[option]
      end

      def respond_to_missing?(name, include_private = false)
        option?(name.to_s.chomp('=')) || super
      end

      class << self
        # The options of the provider classes whose configuration key is
        # +key+ (several classes may share one), or nil when no class has it.
        #
        # @param key [Symbol, String]
        # @return [Array<Option>, nil]
        def options_for(key)
          key = key.to_sym
          classes = provider_classes.select { |klass| config_key_of(klass) == key }
          return nil if classes.empty?

          classes.flat_map { |klass| klass.respond_to?(:config_options) ? klass.config_options.values : BASE_OPTIONS }
                 .reverse.uniq(&:name).reverse
        end

        # @return [Array<Symbol>] every configuration key a provider class has
        def known_keys = provider_classes.filter_map { |klass| config_key_of(klass) }.uniq.sort

        private

        # Every {Provider} subclass, and every class registered with
        # {Providers.register} (a {Providers::Base} subclass among them).
        # Subclasses are read rather than the registry alone, so a test
        # stub that swaps the registry's classes leaves the keys alone.
        def provider_classes
          list = defined?(Cosmos::Llm::Provider) ? Cosmos::Llm::Provider.config_classes : []
          return list unless defined?(Cosmos::Llm::Providers) && Cosmos::Llm::Providers.respond_to?(:registry)

          list | Cosmos::Llm::Providers.registry.values | Cosmos::Llm::Providers.registry_aliases.values
        end

        def config_key_of(klass)
          (klass.respond_to?(:config_key) ? klass.config_key : klass.slug).to_sym
        rescue StandardError
          nil
        end
      end

      # @api private
      # @return [Boolean] whether +text+ looks like an option name, so a
      #   typo raises {ConfigurationError} while conversions (+to_ary+)
      #   still get NoMethodError
      def self.option_name?(text) = text.match?(/\A[a-z][a-z0-9_]*\z/) && !text.start_with?('to_')

      private

      def canonical(name)
        @names.fetch(name.to_sym) do
          raise ConfigurationError,
                "unknown #{@key} option #{name.to_s.inspect}; #{@key} takes #{@names.keys.sort.join(', ')}"
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
