# frozen_string_literal: true

require 'uri'
require 'cosmos/llm/errors'
require 'cosmos/llm/http_client'
require 'cosmos/llm/completion_request'
require 'cosmos/llm/protocol'
require 'cosmos/llm/stream_accumulator'
require 'cosmos/llm/providers/base'
require 'cosmos/llm/provider_errors'
require 'cosmos/llm/attachment'
require 'cosmos/llm/provider_settings'

module Cosmos
  module Llm
    # A provider: *where* requests go and *who* sends them.
    #
    # It holds the base URL, the API key and the HTTP connections, and
    # declares the {Protocol}s it speaks. The protocol decides *how*: it
    # renders the request body, names the endpoint and parses the response.
    # A provider that speaks an existing protocol is mostly declarations:
    #
    # @example An OpenAI-compatible provider
    #   class Acme < Cosmos::Llm::Provider
    #     BASE_URL = 'https://api.acme.test/v1'
    #     api_key_env 'ACME_API_KEY'
    #     protocol :chat_completions, Cosmos::Llm::Protocols::ChatCompletions
    #   end
    #   Cosmos::Llm::Providers.register(:acme, Acme)
    #
    # Hooks a provider overrides when it needs to:
    #
    # - {#headers}: auth and other headers per operation (default: bearer
    #   token);
    # - {#query_params}: query parameters per operation (Google's +key+,
    #   Azure's +api-version+);
    # - {#base_url_for}: a base URL that depends on the model (Azure);
    # - {#prepare_request}: a request decorator (OpenRouter routing);
    # - {#finalize_body}: last edits to the rendered body;
    # - {#error_class_for}: which error a status raises;
    # - {#retry_delay_ms}: how long rate-limit headers ask to wait.
    class Provider < Providers::Base
      include ProviderErrors

      OPERATIONS = %i[chat stream embed models].freeze

      class << self
        # Declares a protocol this provider speaks. The first one declared is
        # the default.
        #
        # @param name [Symbol]
        # @param klass [Class<Protocol>]
        # @param options [Hash] passed to +klass.new+ (e.g. +response_class:+)
        # @return [void]
        def protocol(name, klass, **options)
          own_protocols[name.to_sym] = [klass, options]
          @default_protocol = name.to_sym if @default_protocol.nil?
        end

        # @return [Hash{Symbol => Array(Class, Hash)}] declared protocols,
        #   inherited ones included
        def protocols
          inherited = superclass.respond_to?(:protocols) ? superclass.protocols : {}
          inherited.merge(own_protocols)
        end

        # @return [Symbol, nil] the protocol used when nothing else is chosen
        def default_protocol
          @default_protocol || (superclass.default_protocol if superclass.respond_to?(:default_protocol))
        end

        # @return [Class<Protocol>, nil]
        def protocol_class(name = default_protocol)
          protocols[name]&.first
        end

        # Operations the default protocol serves that this provider does not.
        #
        # @param operations [Array<Symbol>]
        # @return [Array<Symbol>]
        def omit_operations(*operations)
          @unsupported = (unsupported_operations + operations).uniq
        end

        # @return [Array<Symbol>]
        def unsupported_operations
          @unsupported || (superclass.respond_to?(:unsupported_operations) ? superclass.unsupported_operations : [])
        end

        # @param operation [Symbol]
        # @return [Boolean]
        def supports?(operation)
          klass = protocol_class
          !klass.nil? && klass.operations.include?(operation) && !unsupported_operations.include?(operation)
        end

        # Environment variable holding the API key.
        #
        # @param name [String, nil] sets it when given
        # @return [String, nil]
        def api_key_env(name = nil)
          @api_key_env = name if name
          @api_key_env
        end

        # Environment variable that overrides +BASE_URL+.
        #
        # @param name [String, nil] sets it when given
        # @return [String, nil]
        def base_url_env(name = nil)
          @base_url_env = name if name
          @base_url_env
        end

        # Name of this provider's entry in {Cosmos::Llm.configuration}.
        #
        # @param name [Symbol, nil] sets it when given
        # @return [Symbol]
        def config_key(name = nil)
          @config_key = name.to_sym if name
          @config_key || slug.to_sym
        end

        # Declares an option of this provider's configuration section
        # ({ProviderSettings}), on top of the ones every provider has
        # (+api_key+, +base_url+, +model+, +embedding_model+). Only declared
        # options can be set: a typo raises {ConfigurationError}.
        #
        # @param name [Symbol]
        # @param secret [Boolean] masked by +inspect+
        # @param aliases [Array<Symbol>] other names for it
        # @return [void]
        # @example
        #   config_option :organization
        def config_option(name, secret: false, aliases: [])
          own_config_options[name.to_sym] = ProviderSettings::Option.new(name: name, secret: secret, aliases: aliases)
        end

        # @return [Hash{Symbol => ProviderSettings::Option}] the declared
        #   options, inherited ones included
        def config_options
          inherited = if superclass.respond_to?(:config_options)
                        superclass.config_options
                      else
                        ProviderSettings::BASE_OPTIONS.to_h { |o| [o.name, o] }
                      end
          inherited.merge(own_config_options)
        end

        # Every subclass, for {ProviderSettings.options_for}.
        #
        # @api private
        # @return [Array<Class>]
        def config_classes = CONFIG_CLASSES_LOCK.synchronize { CONFIG_CLASSES.dup }

        # @api private
        def inherited(subclass)
          super
          CONFIG_CLASSES_LOCK.synchronize { CONFIG_CLASSES << subclass }
        end

        # Defines the response classes of the default protocol under this
        # provider's old names (+GroqResponse+, +GroqChoice+, ...), so code
        # that names them keeps working. Names already defined are kept.
        #
        # @param prefix [String]
        # @return [void]
        def legacy_constants(prefix)
          protocol_class.legacy_classes.each do |suffix, klass|
            name = "#{prefix}#{suffix}"
            const_set(name, klass) unless const_defined?(name, false)
          end
        end

        def stream? = supports?(:stream)

        def renders_messages? = protocol_class&.renders_messages? || false

        private

        def own_protocols
          @own_protocols ||= {}
        end

        def own_config_options
          @own_config_options ||= {}
        end
      end

      CONFIG_CLASSES = [] # rubocop:disable Style/MutableConstant -- grows as subclasses are defined, under the lock
      CONFIG_CLASSES_LOCK = Mutex.new
      private_constant :CONFIG_CLASSES, :CONFIG_CLASSES_LOCK

      # @return [ConfigContext] the context this provider was built in: its
      #   key, base URL, transport, attachment limits and model registry
      #   come from there
      attr_reader :config_context

      # @return [String] the base URL requests go to
      attr_reader :base_url

      # @param api_key [String, nil] defaults to {#default_api_key}
      # @param base_url [String, nil] defaults to {#default_base_url}
      def initialize(api_key: nil, base_url: nil)
        @config_context = Cosmos::Llm.current_context
        super(api_key: api_key)
        @base_url = base_url || default_base_url
        @connections = {}
        @protocols = {}
        @transport_options = {}
      end

      # Timeouts and retries for this provider's requests: its
      # configuration's transport with this provider's overrides.
      #
      # @return [Transport::Settings]
      def transport
        base = configuration.transport
        @transport_options.empty? ? base : base.merge(@transport_options)
      end

      # Overrides the configured transport settings for this provider.
      #
      # @param options [Hash, Transport::Settings] see {Transport::Settings#merge}
      def transport=(options)
        options = options.to_h
        Transport::Settings.new.merge(options) # validates the keys
        @transport_options = options
        @connections.clear
      end

      # The configured key, or the one in {.api_key_env}.
      #
      # @return [String, nil]
      def default_api_key
        configured_api_key || (self.class.api_key_env && ENV.fetch(self.class.api_key_env, nil))
      end

      # The configured base URL (+base_url+ in this provider's
      # configuration section, which +CLLM__<PROVIDER>__BASE_URL+
      # sets), else +ENV[base_url_env]+, else +BASE_URL+.
      #
      # Request paths are joined to it, so a gateway or proxy with a path
      # prefix (+https://gw.example/anthropic+) keeps the prefix.
      #
      # @return [String, nil]
      def default_base_url
        env = self.class.base_url_env
        configured_base_url || (env && ENV.fetch(env, nil)) ||
          (self.class.const_defined?(:BASE_URL) ? self.class::BASE_URL : nil)
      end

      # When true, the model registry is not consulted for capability
      # checks: a model it lists as lacking structured output, or as a chat
      # model when embedding, is sent the request anyway. For private,
      # local or renamed models the registry would misjudge. Costs are
      # still priced from the registry where it has an entry.
      #
      # @return [Boolean]
      # Unset (nil) on the provider, the configuration's
      # +assume_model_exists+ decides.
      #
      # @return [Boolean]
      def assume_model_exists?
        (@assume_model_exists.nil? ? configuration.assume_model_exists : @assume_model_exists) == true
      end

      # @param value [Boolean, nil] see {#assume_model_exists?}
      attr_writer :assume_model_exists

      # Fetches attachment URLs the protocol cannot pass on
      # ({Attachment::Fetcher}). A {Client} sets one that checks its egress
      # policy; a provider used on its own gets one with no policy.
      #
      # @return [#call]
      def attachment_fetcher
        @attachment_fetcher ||= Attachment::Fetcher.new(max_bytes: configuration.attachment_max_bytes)
      end

      # @param fetcher [#call, nil]
      attr_writer :attachment_fetcher

      # The protocol to use for +model+ and +operation+. Every provider has
      # one protocol today; this is where one that speaks several (OpenAI
      # chat completions and Responses) would choose.
      #
      # @param _model [String, nil]
      # @param operation [Symbol]
      # @return [Protocol]
      def protocol_for(_model, operation:)
        name = self.class.default_protocol
        return protocol_instance(name) if self.class.supports?(operation)

        raise UnsupportedOperationError.new(provider: slug, operation: operation)
      end

      # Whether a schema request for +model+ can be sent: the protocol can
      # ask for output matching a schema ({Protocol#structured_output?}),
      # and the model registry does not say +model+ lacks it. A model the
      # registry does not know, or whose entry does not say, is given the
      # benefit of the doubt.
      #
      # @param model [String, nil]
      # @return [Boolean]
      def structured_output?(model = nil)
        return false unless protocol_for(model, operation: :chat).structured_output?

        registry_info(model)&.supports_structured_output != false
      rescue UnsupportedOperationError, NotImplementedError
        false
      end

      # @return [HttpClient] the connection to {#base_url}
      def conn = connection(@base_url)

      # Sends a chat request and returns the protocol's response object.
      #
      # @param options [Hash, CompletionRequest]
      # @param before_send [#call, nil] gets the rendered body and returns
      #   the body to send (see {Client#reply})
      # @return [Object] e.g. {Protocols::ChatCompletions::Response}
      # @raise [UnsupportedParameterError] for an option the protocol cannot carry
      def completion(options = {}, before_send: nil, **more)
        request, protocol = chat_request(Provider.merge_options(options, more), :chat)
        body = rendered_body(:chat, protocol.render_chat(request, provider: slug), request, before_send)
        path = endpoint(:chat, protocol.chat_path(request.model), protocol.chat_query)
        response = post_json(:chat, request.model, path, body)
        handle_response(response, protocol) { |b| protocol.wrap_chat(b, provider: slug) }
      rescue Error => e
        raise e.attribute_to(slug)
      end

      # Streams a chat request, yielding a {StreamChunk} for every event that
      # carries something, and returns the assistant {Message} the stream
      # amounts to (the same blocks and +meta+ a non-streamed call parses).
      #
      # An event that is a bare error object raises mid-stream, after the
      # block has seen the chunks before it. A stream that ends early
      # returns what arrived, with +meta[:finish_reason]+ nil.
      #
      # @param options [Hash, CompletionRequest]
      # @param before_send [#call, nil] as for {#completion}
      # @yield [StreamChunk]
      # @return [Message]
      # @raise [ToolCallParseError, ToolCallTruncatedError] for tool
      #   arguments that are not valid JSON once the stream ends
      def stream(options = {}, before_send: nil, **more, &block)
        request, protocol = chat_request(Provider.merge_options(options, more), :stream)
        acc = StreamAccumulator.new
        state = protocol.stream_state
        response = open_stream(request, protocol, before_send) do |event|
          stream_event(protocol, state, acc, event, &block)
        end
        handle_response(response, protocol) { protocol.stream_message(acc, state, provider: slug) }
      rescue Error => e
        raise e.attribute_to(slug)
      end

      # Options given as keywords (+completion(model: ..., messages: ...)+)
      # land in +more+ once the method takes a keyword of its own.
      #
      # @api private
      def self.merge_options(options, more)
        more.empty? ? options : (options || {}).to_h.merge(more)
      end

      # Sends an embedding request and returns the protocol's response
      # object, which answers +embedding+ (the first vector), +embeddings+
      # (one per input, in input order), +usage+ and +to_embedding+ (an
      # {Embedding}).
      #
      # Before anything is sent it raises {UnsupportedOperationError} when
      # this provider has no embeddings endpoint, or when the model registry
      # lists +model+ for this provider as a chat model ({#embedding_model?}),
      # and {UnsupportedParameterError} for an option the protocol cannot
      # carry (+dimensions:+ on Hugging Face).
      #
      # @param model [String]
      # @param input [String, Array<String>]
      # @param options [Hash] +dimensions:+ and provider options
      # @return [Object] the protocol's embedding response
      def embedding(model:, input:, **options)
        protocol = embed_protocol(model, options)
        body = finalize_body(:embed, protocol.render_embed(model: model, input: input, **options), nil)
        path = endpoint(:embed, protocol.embed_path(model, batch: input.is_a?(Array)), {})
        response = post_json(:embed, model, path, body)
        handle_response(response, protocol) { |b| protocol.wrap_embed(b) }
      rescue Error => e
        raise e.attribute_to(slug)
      end

      # Whether +model+ may be sent an embedding request: false only when
      # the model registry has an entry for it on this provider that
      # describes a chat model (+kind: "chat"+ with a context window or a
      # price, so a bare user entry does not count). Unknown models get the
      # benefit of the doubt, and {#assume_model_exists?} skips the registry.
      #
      # @param model [String, nil]
      # @return [Boolean]
      def embedding_model?(model)
        info = registry_info(model)
        info.nil? || info.kind == 'embedding' || !info.known?
      end

      # @return [Array<String>] model ids from the provider's model list
      def models
        protocol = protocol_for(nil, operation: :models)
        response = conn.get(endpoint(:models, protocol.models_path, {})) do |req|
          req.headers.merge!(headers(:models))
        end

        handle_response(response, protocol) { |b| protocol.parse_models(b) }
      rescue Error => e
        raise e.attribute_to(slug)
      end

      private

      # @return [String] the slug requests are tagged with
      def slug = self.class.slug

      def configured_api_key = configured(:api_key)

      def configured_base_url = configured(:base_url)

      # The context this provider was built in (the current one for a
      # subclass that skipped {#initialize}).
      def context = @config_context || Cosmos::Llm.current_context

      # The {Configuration} of {#context}.
      def configuration = context.configuration

      # An option from this provider's configuration section.
      def configured(setting) = configuration.provider_option(self.class.config_key, setting)

      # What the model registry says about +model+ on this provider, for
      # capability checks; nil when it says nothing.
      #
      # @param model [String, nil]
      # @return [ModelInfo, nil]
      def registry_info(model)
        return nil if model.nil? || model.to_s.empty? || assume_model_exists?

        context.model_info(model, provider: slug)
      end

      # The protocol for an embedding request to +model+ with +options+.
      #
      # @raise [UnsupportedOperationError] when the provider has no
      #   embeddings endpoint or the registry lists +model+ as a chat model
      # @raise [UnsupportedParameterError] for an option the protocol rejects
      def embed_protocol(model, options)
        protocol = protocol_for(model, operation: :embed)
        bad = (protocol.rejected_options(:embed) & options.keys.map(&:to_s)).first
        raise UnsupportedParameterError.new(bad, provider: slug, operation: :embed) if bad
        return protocol if embedding_model?(model)

        raise UnsupportedOperationError.new(
          provider: slug, operation: :embed, model: model,
          reason: 'the model registry lists it as a chat model; use an embedding model, ' \
                  "or register it with kind: 'embedding'"
        )
      end

      def protocol_instance(name)
        @protocols[name] ||= begin
          klass, options = self.class.protocols.fetch(name)
          klass.new(**options)
        end
      end

      def chat_request(options, operation)
        request = prepare_request(CompletionRequest.from_options(options))
        request = resolve_reasoning(request)
        protocol = protocol_for(request.model, operation: operation)
        protocol.check_options!(operation, request, provider: slug)
        [prepare_attachments(request, protocol), protocol]
      end

      # Fits the request's images, documents and audio to the protocol and
      # model ({Attachment::Preparer}): kept, fetched, converted to text, or
      # refused with {UnsupportedAttachmentError}, before anything is sent.
      def prepare_attachments(request, protocol)
        return request unless request.ir_messages? && request.messages.any? { |m| attachments?(m) }

        preparer = Attachment::Preparer.new(protocol: protocol, provider: slug, model: request.model,
                                            model_info: registry_info(request.model), fetcher: attachment_fetcher,
                                            converters: configuration.attachment_converters)
        messages = preparer.call(request.messages)
        messages == request.messages ? request : request.with(messages: messages)
      end

      def attachments?(message)
        return false unless message.is_a?(Message)

        media = ->(b) { Attachment::Preparer.media?(b) }
        message.content.any? { |b| media[b] || (b.is_a?(Block::ToolResult) && b.content.any?(&media)) }
      end

      # Fits the request's reasoning to what the model registry lists for
      # the model ({Reasoning#resolve}): a model known not to reason raises
      # {ConfigurationError}, an unlisted effort moves to the nearest listed
      # one, a budget is clamped, and +:default+ becomes a concrete setting.
      def resolve_reasoning(request)
        reasoning = request.reasoning
        return request if reasoning.nil? || !reasoning.on?

        info = request.model && context.model_info(request.model, provider: slug)
        resolved = reasoning.resolve(info, model: request.model)
        resolved == reasoning ? request : request.with(reasoning: resolved)
      end

      # Posts a streamed request, handing each parsed event to the block.
      def open_stream(request, protocol, before_send = nil, &on_event)
        body = rendered_body(:stream, protocol.render_chat(request, provider: slug, stream: true), request, before_send)
        path = endpoint(:stream, protocol.chat_path(request.model, stream: true), protocol.chat_query(stream: true))
        connection_for(request.model).post_stream(path) do |stream|
          stream.on_chunk(&on_event)
          stream.headers.merge!(headers(:stream))
          stream.headers['Accept'] = 'text/event-stream'
          stream.body = body
        end
      end

      # The body to send: the protocol's rendering, finalized by the
      # provider, then handed to the caller's +before_send+ hook if any.
      def rendered_body(operation, body, request, before_send)
        body = finalize_body(operation, body, request)
        before_send ? before_send.call(body) : body
      end

      # Parses one event, folds its chunks into +acc+ and yields the ones
      # that carry something. An error event raises.
      def stream_event(protocol, state, acc, event)
        if (error = protocol.stream_error(event))
          raise stream_error(protocol, error)
        end

        protocol.parse_stream_event(event, state).each do |chunk|
          acc.push(chunk)
          yield chunk if block_given? && !chunk.empty?
        end
      end

      def connection(url)
        settings = transport
        @connections[[url, settings]] ||= HttpClient.new(url: url, settings: settings,
                                                         retry_delay: method(:retry_delay_ms))
      end

      # @param _model [String, nil]
      # @return [HttpClient]
      def connection_for(model) = connection(base_url_for(model))

      # POSTs +body+ to +path+ on the connection for +model+.
      def post_json(operation, model, path, body)
        connection_for(model).post(path) do |req|
          req.headers.merge!(headers(operation))
          req.body = body
        end
      end

      # --- hooks ----------------------------------------------------------

      # @param _model [String, nil]
      # @return [String] the base URL for a request to +model+
      def base_url_for(_model) = @base_url

      # @param _operation [Symbol]
      # @return [Hash] request headers
      def headers(_operation) = { 'Authorization' => "Bearer #{@api_key}" }

      # @param _operation [Symbol]
      # @return [Hash] query parameters the provider adds
      def query_params(_operation) = {}

      # @param request [CompletionRequest]
      # @return [CompletionRequest]
      def prepare_request(request) = request

      # @param _operation [Symbol]
      # @param body [Hash]
      # @param _request [CompletionRequest, nil]
      # @return [Hash]
      def finalize_body(_operation, body, _request) = body

      # The error class a status raises before the protocol's error codes
      # and the pattern table refine it: {STATUS_ERRORS}, else
      # {InvalidRequestError} for another 4xx, {ServerError} for another
      # 5xx and {APIError} for anything else.
      #
      # @param status [Integer]
      # @return [Class<Error>]
      def error_class_for(status)
        STATUS_ERRORS.fetch(status) do
          case status
          when 400..499 then InvalidRequestError
          when 500..599 then ServerError
          else APIError
          end
        end
      end

      # Statuses with a class of their own.
      STATUS_ERRORS = {
        401 => AuthenticationError, 402 => InsufficientQuotaError, 403 => AuthenticationError,
        404 => ResourceNotFoundError, 429 => RateLimitError, 503 => ServiceUnavailableError,
        529 => OverloadedError
      }.freeze
      private_constant :STATUS_ERRORS

      # How long a retryable response asks the client to wait. Override to
      # read a provider's own reset headers.
      #
      # @param headers [Hash] response headers
      # @param now [Time]
      # @return [Integer, nil] milliseconds
      def retry_delay_ms(headers, now) = Transport.retry_after_ms(headers, now: now)

      # --- plumbing -------------------------------------------------------

      # The path relative to the base URL. A protocol's absolute path
      # (+/v1/messages+) is made relative, so a base URL's own path is kept.
      def endpoint(operation, path, protocol_query)
        path = path.delete_prefix('/')
        query = query_params(operation).merge(protocol_query)
        query.empty? ? path : "#{path}?#{URI.encode_www_form(query)}"
      end

      # Yields the body of a 2xx response; raises for any other status.
      #
      # @param response [HttpClient::Response]
      # @param protocol [Protocol] reads the error message
      def handle_response(response, protocol = protocol_instance(self.class.default_protocol))
        return block_given? ? yield(response.body) : response.body if (200..299).cover?(response.status)

        raise response_error(response, protocol)
      end
    end
  end
end
