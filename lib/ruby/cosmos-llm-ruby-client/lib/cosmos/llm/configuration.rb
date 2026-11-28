# frozen_string_literal: true

require 'json'
require 'cosmos/llm/transport'
require 'cosmos/llm/egress'
require 'cosmos/llm/config'
require 'cosmos/llm/provider_settings'

module Cosmos
  module Llm
    # The settings requests are made with: provider sections (keys, base
    # URLs, default models), transport, egress policy, logging, attachment
    # limits and the model registry.
    #
    # +Cosmos::Llm.configuration+ is the default one. {Cosmos::Llm.context}
    # copies it into an isolated {ConfigContext} for one tenant or request.
    #
    # ## Sources, lowest precedence first
    #
    # 1. defaults;
    # 2. a config file ({Config}): +CLLM_CONFIG_FILE+, else the first of
    #    +$XDG_CONFIG_HOME/cosmos-llm/config.{json,yml,yaml}+ (by default
    #    under +~/.config+); an empty +CLLM_CONFIG_FILE+ reads none;
    # 3. +CLLM__<PROVIDER>__<OPTION>+ environment variables;
    # 4. code (+config.openai.api_key = ...+, {#update}).
    #
    # ## Provider sections
    #
    # +config.openai+ is a {ProviderSettings} holding the options the
    # provider class declares. An unknown provider (+config.opneai+) or
    # option (+config.openai.api_kye+) raises {ConfigurationError}. The
    # environment is read leniently: a variable naming an unknown option
    # is skipped with a warning, and one naming a provider not registered
    # yet is kept until it is.
    #
    # @example
    #   config = Cosmos::Llm::Configuration.new
    #   config.openai.api_key = 'sk-...'
    #   config.anthropic = { api_key: 'sk-ant-...', model: 'claude-sonnet-4-6' }
    #   config.default_provider = 'anthropic'
    #
    # @example Environment variables
    #   # CLLM__OPENAI__API_KEY=sk-...  CLLM__OPENAI__MODEL=gpt-4o
    #   Cosmos::Llm::Configuration.new.openai.model # => "gpt-4o"
    #
    # @see Config
    # @see ConfigContext
    class Configuration
      # Prefix for environment variables read by {#load_from_env}.
      ENV_PREFIX = 'CLLM__'

      # Former prefix, still accepted with a deprecation warning.
      LEGACY_ENV_PREFIX = 'DLLM__'

      ENV_PREFIXES = [ENV_PREFIX, LEGACY_ENV_PREFIX].freeze
      private_constant :ENV_PREFIXES

      # Environment variable naming the config file ({.config_file}).
      CONFIG_FILE_ENV = 'CLLM_CONFIG_FILE'

      # Top-level settings a {Config} and {#update} set.
      SETTINGS = (Config.members - [:providers]).freeze

      # @return [String] The default provider name to use when none is specified
      attr_accessor :default_provider

      # Timeouts and retries for every provider, unless a client overrides
      # them (see {Transport::Settings#merge} for the options).
      #
      # @example
      #   Cosmos::Llm.configure do |config|
      #     config.transport = { timeout: 120, max_retries: 5 }
      #   end
      #
      # @return [Transport::Settings]
      def transport = @transport ||= Transport::Settings.new

      # @param value [Transport::Settings, Hash, nil] +nil+ restores the defaults
      def transport=(value)
        @transport = value.nil? ? nil : Transport::Settings.coerce(value)
      end

      # The egress policy every request made with this configuration is
      # checked against, before a client's own ({Client#with_egress_policy}):
      # both must allow a request. Allows everything unless set.
      #
      # @return [Egress::Policy]
      def egress_policy = @egress_policy || Egress::Policy.enabled

      # @param value [Egress::Policy, Hash, nil] nil restores the default
      def egress_policy=(value)
        @egress_policy = value.nil? ? nil : Egress::Policy.coerce(value)
      end

      # @return [Boolean, nil] skip the model registry's capability checks
      #   for every client that does not say otherwise (see
      #   {Provider#assume_model_exists?})
      attr_accessor :assume_model_exists

      # @return [Logger, nil] where {Instrumentation} writes one line per
      #   event (and bodies, with {#log_bodies}); nil logs nothing
      attr_accessor :logger

      # @return [Symbol, nil] the lowest level written to {#logger}
      #   (+:debug+, +:info+, +:warn+, +:error+); nil means +:info+
      attr_accessor :log_level

      # @return [Boolean] log request and response bodies at +:debug+,
      #   credentials scrubbed ({Instrumentation::BodyFilter}). Off by
      #   default: bodies hold the conversation.
      attr_accessor :log_bodies

      # @return [Boolean] keep only the status, provider and error code in
      #   the messages of provider errors, and leave +provider_message+
      #   nil. Off by default. Providers sometimes echo the prompt back in
      #   error text, so turn it on where error messages reach logs or
      #   users that must not see conversations.
      attr_accessor :redact_error_messages

      # Converters that turn an attachment a provider or model cannot take
      # into text, keyed by MIME type (+"text/csv"+, +"image/*"+, +"*"+);
      # see {Attachment::Converters}. Starts with the shipped text
      # converter under +"*"+.
      #
      # @example
      #   config.attachment_converters['application/vnd.openxmlformats-officedocument.wordprocessingml.document'] =
      #     [->(att) { Docx.to_text(att.data) }]
      #
      # @return [Hash{String => Array<#call>}]
      def attachment_converters
        @attachment_converters ||= Attachment::Converters.defaults
      end

      # @param table [Hash{String => Array<#call>}, nil] nil restores the defaults
      attr_writer :attachment_converters

      # @return [Integer] the largest attachment the client fetches itself
      #   (bytes); defaults to {Attachment::Fetcher::MAX_BYTES}
      def attachment_max_bytes = @attachment_max_bytes || Attachment::Fetcher::MAX_BYTES

      # @param bytes [Integer, nil]
      attr_writer :attachment_max_bytes

      # The model registry requests made with this configuration consult:
      # the one set here, else one read from the snapshot, the user
      # override files and {#models_file}, else the shared
      # {Cosmos::Llm.shared_model_registry}.
      #
      # A {ConfigContext} copies the reference, so registering a model in
      # an inherited registry changes it for everyone who shares it. Give a
      # tenant its own with +config.model_registry = ...+ or {#models_file}.
      #
      # @return [ModelRegistry]
      def model_registry
        @model_registry || file_registry || Cosmos::Llm.shared_model_registry
      end

      # @param registry [ModelRegistry, nil] nil goes back to the default
      attr_writer :model_registry

      # @return [String, nil] a model override file read on top of the
      #   usual ones ({ModelRegistry::Loading#override_paths}) into this
      #   configuration's own registry
      attr_reader :models_file

      # @param path [String, nil]
      def models_file=(path)
        @models_file = path && File.expand_path(path)
        @file_registry = nil
      end

      # @return [Hash{Symbol => ProviderSettings}] the provider sections
      #   used so far, by configuration key
      attr_reader :providers

      # Reads the config file ({.config_file}) and the environment.
      #
      # @param file [String, nil, false] a config file to read instead of
      #   {.config_file}; false reads none
      def initialize(file: nil)
        @file = file
        reset
      end

      # Clears every setting and reads the config file and the environment
      # again.
      #
      # @return [void]
      def clear = reset

      # @api private
      def initialize_copy(source)
        super
        @providers = source.providers.transform_values(&:dup)
        @pending = source.pending_sections.transform_values(&:dup)
        @attachment_converters = source.attachment_converters.transform_values(&:dup)
      end

      # The section for provider +key+, created on first use (with what
      # the file and the environment hold for it).
      #
      # @param key [Symbol, String] a configuration key (+:openai+)
      # @return [ProviderSettings]
      # @raise [ConfigurationError] when no provider class has that key
      def provider(key)
        key = key.to_sym
        @providers[key] || @providers[key] = new_section(key)
      end

      # One provider option, or nil when unset or blank, or when the
      # provider or option is unknown. What providers read.
      #
      # @param key [Symbol, String]
      # @param option [Symbol, String]
      # @return [Object, nil]
      def provider_option(key, option)
        section = @providers[key.to_sym] || (ProviderSettings.options_for(key) && provider(key))
        value = section&.option?(option) ? section[option] : nil
        value.nil? || value.to_s.strip.empty? ? nil : value
      end

      # Sets top-level settings and provider sections from a hash in the
      # {Config} shape, or with provider keys at the top level:
      #
      #   config.update(default_provider: 'anthropic', anthropic: { api_key: '...' },
      #                 transport: { timeout: 60 })
      #
      # @param settings [Hash, Config]
      # @return [self]
      # @raise [ConfigurationError] for an unknown key or option
      def update(settings = {}, **more)
        settings = settings.to_h.merge(more).transform_keys(&:to_sym)
        providers = settings.delete(:providers).to_h
        settings.reject! do |key, value|
          next false if SETTINGS.include?(key) || key == :v

          providers[key] = value
        end
        apply(Config.from_h(settings), strict: true)
        providers.each { |key, values| provider(key).merge!(values) }
        self
      end

      # Reads a config file over the current settings.
      #
      # @param path [String]
      # @return [self]
      # @raise [ConfigurationError]
      def load_file(path)
        apply(Config.load(File.expand_path(path)), strict: false)
        self
      end

      # The data in this configuration, secrets included ({Config#inspect}
      # masks them). Leaves out the logger, converters and registry object.
      #
      # @return [Config]
      def to_config
        sections = @providers.transform_values(&:to_h).reject { |_, h| h.empty? }
        Config.new(default_provider: default_provider, providers: sections, transport: @transport,
                   egress_policy: @egress_policy, log_level: log_level, log_bodies: log_bodies,
                   redact_error_messages: redact_error_messages, attachment_max_bytes: @attachment_max_bytes,
                   assume_model_exists: assume_model_exists, models_file: models_file)
      end

      # @return [String] with secrets masked
      def inspect
        sections = @providers.values.reject(&:empty?).map(&:inspect)
        "#<#{self.class.name} default_provider=#{default_provider.inspect} providers=[#{sections.join(', ')}]>"
      end
      alias to_s inspect

      # Loads API keys from Datasette LLM's +keys.json+
      # (+~/.config/io.datasette.llm/keys.json+) for the providers it names.
      # A missing file does nothing; an unreadable one warns.
      #
      # @return [void]
      def load_from_datasette
        config_file = File.expand_path('~/.config/io.datasette.llm/keys.json')

        return unless File.exist?(config_file)

        begin
          config_data = JSON.parse(File.read(config_file))

          Cosmos::Llm::Providers.providers.each do |name|
            next unless config_data[name.to_s] && ProviderSettings.options_for(name)

            provider(name).api_key = config_data[name.to_s]
          end
        rescue JSON::ParserError
          warn "Error parsing Datasette LLM configuration file at #{config_file}"
          warn 'The file may be corrupted. Please check the JSON format.'
        rescue StandardError => e
          warn "Error loading Datasette LLM configuration: #{e.message}"
          warn 'Continuing with environment variable and programmatic configuration.'
        end
      end

      # Reads +CLLM__<PROVIDER>__<OPTION>+ variables (+CLLM__OPENAI__API_KEY+,
      # +CLLM__ANTHROPIC__MODEL+). Blank values are skipped, as is an option
      # the provider does not declare (with a warning).
      #
      # @return [void]
      def load_from_env
        legacy = []
        ENV.each do |key, value|
          provider, setting = parse_env_key(key, value)
          next unless provider

          if key.start_with?(LEGACY_ENV_PREFIX)
            legacy << key
            # The current prefix wins when both are set.
            next if ENV.key?(ENV_PREFIX + key.delete_prefix(LEGACY_ENV_PREFIX))
          end

          set_lenient(provider, setting, value, key)
        end
        warn_legacy_env(legacy) unless legacy.empty?
      end

      # +config.openai+ and +config.openai = { ... }+ for every provider
      # configuration key; anything else raises {ConfigurationError}.
      #
      # A Hash (or anything with +to_h+, such as an OpenStruct) given to
      # the setter is merged into the section.
      def method_missing(method_name, *args)
        name = method_name.to_s
        setter = name.end_with?('=')
        key = name.chomp('=').to_sym
        return super unless args.size == (setter ? 1 : 0) && ProviderSettings.option_name?(key.to_s)

        unknown_provider!(key) unless ProviderSettings.options_for(key)
        return provider(key) unless setter

        provider(key).merge!(args.first.to_h)
        args.first
      end

      def respond_to_missing?(method_name, include_private = false)
        !ProviderSettings.options_for(method_name.to_s.chomp('=')).nil? || super
      end

      class << self
        attr_accessor :legacy_env_warned

        # The config file the default configuration reads:
        # +CLLM_CONFIG_FILE+ (empty for none), else the first of
        # +cosmos-llm/config.json+, +.yml+, +.yaml+ under
        # +$XDG_CONFIG_HOME+ (default +~/.config+) that exists.
        #
        # @return [String, nil]
        def config_file
          if ENV.key?(CONFIG_FILE_ENV)
            path = ENV.fetch(CONFIG_FILE_ENV).strip
            return path.empty? ? nil : File.expand_path(path)
          end

          dir = File.join(ENV.fetch('XDG_CONFIG_HOME') { File.join(Dir.home, '.config') }, 'cosmos-llm')
          %w[config.json config.yml config.yaml].map { |f| File.join(dir, f) }.find { |p| File.file?(p) }
        rescue ArgumentError # no home directory
          nil
        end

        # @api private
        def warned_env = @warned_env ||= {}
      end

      protected

      # Values from the file and the environment for providers whose
      # section has not been made, by key.
      #
      # @api private
      attr_reader :pending_sections

      private

      def reset
        @providers = {}
        @pending_sections = {}
        @default_provider = 'openai'
        @transport = @egress_policy = @assume_model_exists = nil
        @logger = @log_level = @log_bodies = @redact_error_messages = nil
        @attachment_converters = @attachment_max_bytes = nil
        @model_registry = @models_file = @file_registry = nil
        path = @file.nil? ? self.class.config_file : @file
        load_file(path) if path && File.file?(path)
        load_from_env
      end

      # Sets the fields a {Config} has set. Provider sections are checked
      # when +strict+; otherwise a section of a provider not registered yet
      # waits in {#pending_sections}.
      def apply(config, strict:)
        SETTINGS.each do |name|
          value = config.public_send(name)
          public_send("#{name}=", value) unless value.nil?
        end
        config.providers.each do |key, values|
          next provider(key).merge!(values) if strict || ProviderSettings.options_for(key)

          (@pending_sections[key.to_sym] ||= {}).merge!(values.to_h { |k, v| [k.to_sym, [v, nil]] })
        end
      end

      # A new section for +key+, with the pending values for it: a file's
      # are checked, the environment's skipped with a warning when unknown.
      def new_section(key)
        options = ProviderSettings.options_for(key) || unknown_provider!(key)
        section = ProviderSettings.new(key, options)
        (@pending_sections.delete(key) || {}).each do |option, (value, env_var)|
          next section[option] = value if env_var.nil? || section.option?(option)

          warn_unknown_env(env_var, key, section)
        end
        section
      end

      def set_lenient(key, option, value, env_var)
        if @providers[key]
          return @providers[key][option] = value if @providers[key].option?(option)

          return warn_unknown_env(env_var, key, @providers[key])
        end
        (@pending_sections[key] ||= {})[option] = [value, env_var]
      end

      def unknown_provider!(key)
        raise ConfigurationError,
              "unknown provider #{key.to_s.inspect} in the configuration; known: " \
              "#{ProviderSettings.known_keys.join(', ')}"
      end

      # Returns +[provider, setting]+ for a +CLLM__PROVIDER__SETTING+ variable,
      # or nil when the key is not ours, is malformed, or the value is blank.
      def parse_env_key(key, value)
        return unless key.start_with?(*ENV_PREFIXES)
        return if value.nil? || value.strip.empty?

        parts = key.split('__')
        return if parts.length < 3

        [parts[1].downcase.to_sym, parts[2].downcase.to_sym]
      end

      def warn_unknown_env(env_var, key, section)
        return if self.class.warned_env[env_var]

        self.class.warned_env[env_var] = true
        warn "Cosmos::Llm: ignoring #{env_var}: #{key} takes #{section.option_names.join(', ')}"
      end

      def warn_legacy_env(keys)
        return if self.class.legacy_env_warned

        self.class.legacy_env_warned = true
        warn "Cosmos::Llm: the #{LEGACY_ENV_PREFIX} environment prefix is deprecated; " \
             "rename #{keys.sort.join(', ')} to use #{ENV_PREFIX}."
      end

      def file_registry
        return nil unless @models_file

        @file_registry ||= ModelRegistry.load(overrides: ModelRegistry.override_paths + [@models_file])
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
