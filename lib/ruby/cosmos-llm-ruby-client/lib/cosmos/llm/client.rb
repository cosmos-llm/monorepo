# frozen_string_literal: true

# This file implements the main Client class that provides a unified interface for interacting
# with different LLM providers. It acts as a facade that delegates operations like completion,
# chat, embedding, and streaming to the appropriate provider instance while handling parameter
# processing, model configuration, and providing convenience methods for quick text completion.
# The client automatically resolves provider classes based on the provider name and manages
# default parameters including model selection.

require 'zeitwerk'
require 'cosmos/llm/protocols/chat_completions'
require 'cosmos/llm/providers'
require 'cosmos/llm/egress'
require 'cosmos/llm/response_schema'
require 'cosmos/llm/instrumentation'
require 'cosmos/llm/embedding'
require 'cosmos/llm/reasoning'
require 'cosmos/llm/think_tags'
require 'cosmos/llm/config_context'

module Cosmos
  module Llm
    # Unified interface for interacting with different LLM providers
    #
    # The Client class provides a facade that delegates operations like completion, chat,
    # embedding, and streaming to the appropriate provider instance while handling parameter
    # processing, model configuration, and providing convenience methods for quick text completion.
    # The client automatically resolves provider classes based on the provider name and manages
    # default parameters including model selection.
    class Client
      # @return [Object] The underlying provider instance
      attr_reader :provider

      # @return [String, nil] The default model to use for requests
      attr_accessor :model

      # @return [Cosmos::Llm::Egress::Policy] this client's own policy,
      #   checked before every request after its context's
      #   ({Configuration#egress_policy}); allows everything unless set
      attr_reader :egress_policy

      # @return [ConfigContext] the context this client was built in (see
      #   {ConfigContext}): its provider's key, base URL, default model,
      #   transport, egress policy and model registry come from there
      attr_reader :context

      # Initializes a new LLM client for the specified provider
      #
      # @param provider_name [Symbol, String, nil] The name of the LLM provider (e.g., :openai, :anthropic), or nil for deferred initialization
      # @param options [Hash] Configuration options for the provider and client
      # @option options [String] :model The default model to use for requests
      # @option options [String] 'model' Alternative string key for model
      # @option options [String] :api_key API key for authentication (provider-specific)
      # @option options [ConfigContext] :context the context to build the
      #   client in; defaults to {Cosmos::Llm.current_context}
      # @option options [Cosmos::Llm::Egress::Policy, Hash] :egress_policy checked before
      #   every request (see {#with_egress_policy}); not passed to the provider
      # @option options [Boolean] :assume_model_exists skip the model
      #   registry's capability checks for this client's models (see
      #   {Provider#assume_model_exists?}); not passed to the provider
      # @option options [Numeric] :timeout, :open_timeout, :stream_idle_timeout,
      #   :max_retries, :retry_base, :retry_max, :retry_policy transport
      #   overrides (see {#with_transport}); not passed to the provider
      # @raise [ArgumentError] If options is not a Hash
      # @raise [NameError] If the provider class cannot be found
      # @example Initialize with OpenAI provider
      #   client = Cosmos::Llm::Client.new(:openai, model: 'gpt-4', api_key: 'sk-...')
      # @example Initialize with Anthropic provider
      #   client = Cosmos::Llm::Client.new(:anthropic, model: 'claude-3-opus-20240229')
      # @example Initialize without provider (use fluent interface)
      #   client = Cosmos::Llm::Client.new.with_provider(:openai).with_model('gpt-4')
      def initialize(provider_name = nil, options = {})
        unless options.is_a?(Hash)
          raise ArgumentError,
                "Options must be a Hash.\n" \
                "Example: Cosmos::Llm.new(:openai, model: 'gpt-4', api_key: 'sk-...')"
        end

        @context = take_context(options)
        @model = take_option(options, :model)
        @egress_policy = take_egress_policy(options)
        @assume_model_exists = take_option(options, :assume_model_exists)
        @transport_options = take_transport_options(options)
        @provider_options = options

        return unless provider_name && !provider_name.to_s.strip.empty?

        build_provider(provider_name)
      end

      # Returns the default parameters to merge with request options
      #
      # @return [Hash] Default parameters including model if set
      def default_params
        @model ? { model: @model } : {}
      end

      # Moves this client to another context (fluent interface): the
      # provider is built again there, so its configured key, base URL and
      # default model come from +context+. Options given to the client
      # (+api_key:+, a model, ...) are kept.
      #
      # @param context [ConfigContext]
      # @return [Client] Returns self for method chaining
      def with_context(context)
        raise ArgumentError, "not a Cosmos::Llm::ConfigContext: #{context.inspect}" unless context.is_a?(ConfigContext)

        @context = context
        @attachment_fetcher = nil
        build_provider(provider_slug) if @provider
        self
      end

      # The configured +embedding_model+ of this client's provider, used
      # by {#embedding} when no model is given and the client's model came
      # from the configuration.
      #
      # @return [String, nil]
      def default_embedding_model
        @provider && configured_option(:embedding_model)
      end

      # Performs a text completion with minimal configuration
      #
      # @param text [String] The input text to complete
      # @param opts [Hash] Additional options (currently unused, reserved for future use)
      # @return [String] The generated completion text
      # @raise [ArgumentError] If text is nil or empty
      # @raise [Cosmos::Llm::APIError] If the API request fails
      # @raise [IndexError] If the response contains no choices
      # @raise [NoMethodError] If the response structure is unexpected
      # @example Text completion with OpenAI
      #   client = Cosmos::Llm::Client.new(:openai, model: 'gpt-4')
      #   response = client.complete('What is the capital of France?')
      #   puts response # => "The capital of France is Paris."
      def complete(text, _opts = {})
        if text.nil? || text.to_s.strip.empty?
          raise ArgumentError,
                "Please provide text to complete.\n" \
                "Example: client.complete('What is the capital of France?')"
        end

        response = completion(process_params(messages: [{ role: 'user', content: text }]))

        choice = response.choices.first
        unless choice
          raise IndexError,
                "The API returned no completion choices.\n" \
                "This may indicate an issue with your request parameters or the API service.\n" \
                "Please verify your model and parameters are correct."
        end

        message = choice.message
        unless message
          raise NoMethodError,
                "The API response format was unexpected (no message in choice).\n" \
                "The provider may have changed their API format.\n" \
                "Please report this issue at: https://github.com/durableprogramming/durable-llm/issues"
        end

        content = message.content
        unless content
          raise NoMethodError,
                "The model did not return any content.\n" \
                "This may occur if the model refused to respond or content was filtered.\n" \
                "Try adjusting your prompt or checking the provider's content policy."
        end

        content
      end
      alias quick_complete complete

      # Performs a completion request
      #
      # @param params [Hash] The completion parameters
      # @option params [String] :model The model to use (overrides default)
      # @option params [Array<Hash>] :messages The conversation messages
      # @option params [Float] :temperature Sampling temperature (0.0-2.0)
      # @option params [Integer] :max_tokens Maximum tokens to generate
      # @option params [Array<Hash>] :tools Tool schemas to offer the model (e.g.
      #   from Cosmos::Llm::Tool::Definition#to_anthropic_schema or #to_openai_schema).
      #   Forwarded to the provider as-is, with no validation or transformation.
      # @option params [ToolChoice, String, Hash] :tool_choice A {ToolChoice}, or
      #   a provider-shaped setting ('auto', 'none', 'required', or a specific
      #   tool selector). A shape {ToolChoice.recognize} reads is lowered for
      #   the provider; any other is forwarded as it is.
      # @return [Object] The completion response object
      # @raise [ArgumentError] If params is not a Hash
      # @raise [Cosmos::Llm::APIError] If the API request fails
      # @example Perform a completion
      #   client = Cosmos::Llm::Client.new(:openai, model: 'gpt-4')
      #   response = client.completion(
      #     messages: [
      #       { role: 'system', content: 'You are a helpful assistant.' },
      #       { role: 'user', content: 'Hello!' }
      #     ],
      #     temperature: 0.7
      #   )
      # @example Perform a completion with tools
      #   tool = Cosmos::Llm::Tool::Preset.webfetch
      #   response = client.completion(
      #     messages: [{ role: 'user', content: 'Fetch https://example.com' }],
      #     tools: [tool.to_anthropic_schema],
      #     tool_choice: 'auto'
      #   )
      def completion(params = {})
        ensure_provider!

        unless params.is_a?(Hash)
          raise ArgumentError,
                "Parameters must be a Hash.\n" \
                "Example: client.completion(messages: [{ role: 'user', content: 'Hello' }])"
        end

        params = process_params(params)
        @context.use do
          check_egress!(:completion, params)
          instrumented(:completion, params) { @provider.completion(params) }
        end
      end

      # Performs a chat completion request (alias for completion)
      #
      # @param params [Hash] The chat parameters
      # @option params [String] :model The model to use (overrides default)
      # @option params [Array<Hash>] :messages The conversation messages
      # @option params [Float] :temperature Sampling temperature (0.0-2.0)
      # @option params [Integer] :max_tokens Maximum tokens to generate
      # @return [Object] The chat response object
      # @raise [ArgumentError] If params is not a Hash
      # @raise [Cosmos::Llm::APIError] If the API request fails
      # @see #completion
      def chat(params = {})
        ensure_provider!

        unless params.is_a?(Hash)
          raise ArgumentError,
                "Parameters must be a Hash.\n" \
                "Example: client.chat(messages: [{ role: 'user', content: 'Hello' }])"
        end

        params = process_params(params)
        @context.use do
          check_egress!(:completion, params)
          instrumented(:completion, params) { @provider.completion(params) }
        end
      end

      # Performs an embedding request
      #
      # @param params [Hash] The embedding parameters including model and input
      # @option params [String] :model The embedding model to use
      # @option params [String, Array<String>] :input The text(s) to embed
      # @return [Object] The embedding response object
      # @raise [ArgumentError] If params is not a Hash or missing required fields
      # @raise [NotImplementedError] If the provider doesn't support embeddings
      # @raise [Cosmos::Llm::APIError] If the API request fails
      # @example Generate embeddings
      #   client = Cosmos::Llm::Client.new(:openai)
      #   response = client.embed(
      #     model: 'text-embedding-ada-002',
      #     input: 'Hello, world!'
      #   )
      def embed(params = {})
        ensure_provider!

        unless params.is_a?(Hash)
          raise ArgumentError,
                "Parameters must be a Hash.\n" \
                "Example: client.embed(model: 'text-embedding-ada-002', input: 'Hello')"
        end

        explicit = params.key?(:model) || params.key?('model')
        params = process_params(params)
        embedding_model = !explicit && (@model.nil? || @model_configured) && default_embedding_model
        params[:model] = embedding_model if embedding_model
        @context.use do
          check_egress!(:embedding, params)
          instrumented(:embedding, params) { @provider.embedding(**params) }
        end
      rescue UnsupportedOperationError
        raise
      rescue NotImplementedError
        raise UnsupportedOperationError.new(
          provider: provider_slug, operation: :embed,
          reason: 'this provider does not support embeddings. Providers that do include openai, google, ' \
                  'cohere, mistral and most other OpenAI-style hosts; for example ' \
                  "Cosmos::Llm.new(:openai).embedding('text', model: 'text-embedding-3-small')"
        )
      end

      # Embeds +input+ and returns an {Embedding}: one vector per input, in
      # input order, with the model and the usage the provider reported.
      # This is the {Embedding}-returning counterpart of {#embed}, and goes
      # through it, so the egress policy, the capability checks and the
      # +request+ / +usage+ events apply.
      #
      # @param input [String, Array<String>]
      # @param model [String, nil] defaults to the client's model
      # @param dimensions [Integer, nil] ask for shorter vectors, where the
      #   provider can ({UnsupportedParameterError} where it cannot)
      # @param options [Hash] provider options (+task_type:+ on Google, ...)
      # @return [Embedding]
      # @raise [UnsupportedOperationError] when the provider has no
      #   embeddings, or the model registry lists +model+ as a chat model
      # @example
      #   e = Cosmos::Llm.new(:openai).embedding(%w[cat dog], model: 'text-embedding-3-small')
      #   e.vectors.size # => 2
      def embedding(input, model: nil, dimensions: nil, **options)
        params = { input: input, **options }
        params[:model] = model if model
        params[:dimensions] = dimensions if dimensions
        response = embed(params)
        Client.embedding_from(response, model: model || @model, provider: provider_slug&.to_s)
      end

      # The {Embedding} of a response object. One without +to_embedding+
      # (a provider outside the gem) is read through +embeddings+ or
      # +embedding+.
      #
      # @api private
      def self.embedding_from(response, model:, provider:)
        return response.to_embedding(model: model, provider: provider) if response.respond_to?(:to_embedding)

        vectors = response.respond_to?(:embeddings) ? response.embeddings : [response.embedding]
        usage = response.respond_to?(:usage) ? response.usage : nil
        Embedding.new(vectors: vectors, model: model, provider: provider, usage: usage)
      end

      # Runs an extraction model (Cloudflare's Clairic) over +state+ and
      # returns an {Extraction}: one typed answer per field. Goes through
      # the egress policy (route +:extraction+) and sends +request+ /
      # +usage+ events. The client's own +model+ is a chat model, so it is
      # not used; the provider's default extraction model is.
      #
      # @param fields [Hash] field name => spec (+type:+ and its options)
      # @param state [String, nil]
      # @param model [String, nil] defaults to the provider's
      # @param options [Hash] +images:+, +documents:+, +reference_date:+,
      #   +options:+
      # @return [Extraction]
      # @raise [UnsupportedOperationError] when the provider has no
      #   extraction models
      # @example
      #   Cosmos::Llm.new(:cloudflare).extract(state: 'Due 3 May', fields: { due: { type: 'date' } })[:due]
      def extract(fields:, state: nil, model: nil, **options)
        ensure_provider!
        unless @provider.respond_to?(:extract)
          raise UnsupportedOperationError.new(provider: provider_slug, operation: :extract,
                                              reason: 'this provider has no extraction models; use :cloudflare')
        end

        params = { fields: fields, state: state, **options }
        params[:model] = model if model
        @context.use do
          check_egress!(:extraction, params)
          instrumented(:extraction, params) { @provider.extract(**params) }
        end
      end

      # Performs a streaming completion request
      #
      # @param params [Hash] The streaming parameters
      # @option params [String] :model The model to use (overrides default)
      # @option params [Array<Hash>] :messages The conversation messages
      # @option params [Float] :temperature Sampling temperature (0.0-2.0)
      # @option params [Integer] :max_tokens Maximum tokens to generate
      # @yield [StreamChunk] each chunk that carries text, thinking, a tool
      #   call fragment, a finish reason or usage
      # @return [Message] the assistant message the stream amounts to
      # @raise [ArgumentError] If params is not a Hash or no block is given
      # @raise [NotImplementedError] If the provider doesn't support streaming
      # @raise [Cosmos::Llm::APIError] If the API request fails
      # @example Stream a completion
      #   client = Cosmos::Llm::Client.new(:openai, model: 'gpt-4')
      #   message = client.stream(messages: [{ role: 'user', content: 'Count to 10' }]) do |chunk|
      #     print chunk.text
      #   end
      #   message.meta[:usage] # => #<data Cosmos::Llm::Usage ...>
      def stream(params = {}, &block)
        ensure_provider!

        unless params.is_a?(Hash)
          raise ArgumentError,
                "Parameters must be a Hash.\n" \
                "Example: client.stream(messages: [{ role: 'user', content: 'Hello' }]) { |chunk| print chunk }"
        end
        unless block_given?
          raise ArgumentError,
                "Streaming requires a block to process chunks.\n" \
                "Example: client.stream(messages: [...]) { |chunk| print chunk }"
        end

        params = process_params(params)
        @context.use do
          check_egress!(:stream, params)
          instrumented(:stream, params) { @provider.stream(params, &block) }
        end
      rescue NotImplementedError
        provider_name = @provider.class.name.split('::').last
        raise NotImplementedError,
              "#{provider_name} does not support streaming.\n" \
              "Use the non-streaming methods instead:\n" \
              "  - client.completion(messages: [...])\n" \
              "  - client.chat(messages: [...])"
      end

      # Checks if the provider supports streaming
      #
      # @return [Boolean] True if streaming is supported, false otherwise
      def stream?
        return false unless @provider

        @provider.stream?
      end

      # Sets the provider for the client (fluent interface)
      #
      # @param provider_name [Symbol, String] The name of the LLM provider
      # @return [Client] Returns self for method chaining
      # @example Fluent provider setting
      #   client = Cosmos::Llm::Client.new
      #   client.with_provider(:openai).with_model('gpt-4').complete('Hello!')
      def with_provider(provider_name)
        if provider_name.nil? || provider_name.to_s.strip.empty?
          available = Cosmos::Llm::Providers.available_providers.join(', ')
          raise ArgumentError,
                "Please specify a provider name.\n\n" \
                "Available providers: #{available}\n\n" \
                "Example: client.with_provider(:openai)"
        end

        build_provider(provider_name)
        self
      end

      # Lists the provider's models, after checking the egress policy.
      #
      # @return [Array<String>] model ids
      # @raise [Cosmos::Llm::Egress::DeniedError] when the policy denies the +models+ route
      def models
        ensure_provider!
        @context.use do
          check_policies!(:models, nil)
          @provider.models
        end
      end

      # Sets the egress policy checked before every request (fluent interface)
      #
      # The default allows everything. A denied request raises
      # {Cosmos::Llm::Egress::DeniedError} and nothing is sent. The policy
      # survives {#with_provider} and {#clone_with}, and is then checked
      # against the new provider's base URL. The context's policy
      # ({Configuration#egress_policy}) is checked too: a request goes out
      # only when both allow it, so a client cannot widen what its
      # context allows.
      #
      # @param policy [Cosmos::Llm::Egress::Policy, Hash, nil] nil restores the default
      # @return [Client] Returns self for method chaining
      # @example Allow one endpoint and one model
      #   policy = Cosmos::Llm::Egress::Policy.allowlist
      #                                        .allow_base_url('https://api.openai.com/v1')
      #                                        .allow_model('gpt-4o')
      #   client.with_egress_policy(policy)
      def with_egress_policy(policy)
        @egress_policy = Egress::Policy.coerce(policy)
        self
      end

      # Overrides timeouts and retries for this client (fluent interface).
      # Unset options keep the context's +transport+. The
      # overrides survive {#with_provider} and {#clone_with}.
      #
      # @param options [Hash] +timeout:+, +open_timeout:+ and
      #   +stream_idle_timeout:+ (seconds), +max_retries:+ (retries after the
      #   first attempt), +retry_base:+ and +retry_max:+ (backoff seconds),
      #   or a whole +retry_policy:+ (+false+ turns retries off)
      # @return [Client] Returns self for method chaining
      # @example
      #   client.with_transport(timeout: 60, max_retries: 0)
      def with_transport(**options)
        Transport::Settings.new.merge(options) # raises on an unknown option
        @transport_options = @transport_options.merge(take_transport_options(options))
        apply_transport
        self
      end

      # Sets the model for subsequent requests (fluent interface)
      #
      # @param model_name [String] The model to use
      # @return [Client] Returns self for method chaining
      # @example Fluent API usage
      #   client = Cosmos::Llm::Client.new(:openai)
      #   client.with_model('gpt-4').complete('Hello!')
      def with_model(model_name)
        @model = model_name
        @model_configured = false
        self
      end

      # Sets temperature for the next request (fluent interface)
      #
      # @param temp [Float] The temperature value (0.0-2.0)
      # @return [Client] Returns self for method chaining
      # @example Fluent temperature setting
      #   client.with_temperature(0.7).complete('Be creative!')
      def with_temperature(temp)
        @next_temperature = temp
        self
      end

      # Sets max tokens for the next request (fluent interface)
      #
      # @param tokens [Integer] Maximum tokens to generate
      # @return [Client] Returns self for method chaining
      # @example Fluent max tokens setting
      #   client.with_max_tokens(500).complete('Write a story')
      def with_max_tokens(tokens)
        @next_max_tokens = tokens
        self
      end

      # Sets tools for the next request (fluent interface)
      #
      # @param tools [Array<Hash>] Array of tool definitions
      # @return [Client] Returns self for method chaining
      # @example Fluent tools setting
      #   tools = [{ type: 'function', function: { name: 'get_weather', ... } }]
      #   client.with_tools(tools).complete('What is the weather?')
      def with_tools(tools)
        @next_tools = tools
        self
      end

      # Sets tool choice for the next request (fluent interface)
      #
      # @param choice [ToolChoice, String, Hash] Tool choice setting ('auto', 'none', or specific
      #   tool); see the +:tool_choice+ option of {#completion}
      # @return [Client] Returns self for method chaining
      # @example Fluent tool choice setting
      #   client.with_tool_choice('auto').with_tools(tools).complete('Help me')
      def with_tool_choice(choice)
        @next_tool_choice = choice
        self
      end

      # Sets system message for the next request (fluent interface)
      #
      # @param message [String] System message content
      # @return [Client] Returns self for method chaining
      # @example Fluent system message setting
      #   client.with_system('You are a helpful assistant').complete('Hello')
      def with_system(message)
        @next_system = message
        self
      end

      # Sets top_p for the next request (fluent interface)
      #
      # @param value [Float] Top-p value (0.0-1.0)
      # @return [Client] Returns self for method chaining
      # @example Fluent top_p setting
      #   client.with_top_p(0.9).complete('Generate text')
      def with_top_p(value)
        @next_top_p = value
        self
      end

      # Sets stop sequences for the next request (fluent interface)
      #
      # @param sequences [Array<String>, String] Stop sequences
      # @return [Client] Returns self for method chaining
      # @example Fluent stop sequences setting
      #   client.with_stop(['\n\n', 'END']).complete('Generate text')
      def with_stop(sequences)
        @next_stop = sequences
        self
      end

      # Asks for output matching a JSON Schema on the next request (fluent
      # interface). It is sent as +response_format+, which each protocol
      # lowers to its native structured output; one that has none raises
      # {UnsupportedParameterError}. Read the reply with {Message#parsed}
      # ({#reply}) or +JSON.parse(response.text)+.
      #
      # @param schema [Hash, #output_json_schema, #to_json_schema, ResponseSchema, nil]
      #   see {ResponseSchema.coerce}; nil clears a pending schema
      # @param name [String, nil]
      # @param strict [Boolean, nil]
      # @return [Client] Returns self for method chaining
      # @example
      #   client.with_schema(Summarize).reply(messages: [Cosmos::Llm::Message.user(text)]).parsed
      def with_schema(schema, name: nil, strict: nil)
        @next_schema = ResponseSchema.coerce(schema, name: name, strict: strict)
        self
      end

      # Whether a schema request for +model+ can be sent: the provider's
      # wire format can ask for output matching a schema, and the model
      # registry does not say the model lacks it ({Provider#structured_output?}).
      #
      # @param model [String, nil] defaults to the client's model
      # @return [Boolean]
      def structured_output?(model = @model)
        @provider.respond_to?(:structured_output?) ? @provider.structured_output?(model) : false
      end

      # Sets the OpenRouter provider-routing preference for the next request
      #
      # Only OpenRouter reads this; sending it to another provider is harmless
      # but does nothing. Like the other fluent setters, it applies to the next
      # request and is then cleared.
      #
      # @param routing [Cosmos::Llm::Providers::OpenRouter::Routing, Hash] the
      #   routing preference
      # @return [self] for method chaining
      # @example Pin the next request to one upstream
      #   Routing = Cosmos::Llm::Providers::OpenRouter::Routing
      #   client.with_provider_routing(Routing.pinned_to('together'))
      #         .completion(messages: msgs)
      def with_provider_routing(routing)
        @next_provider_routing = routing
        self
      end

      # Creates a copy of the client with different configuration
      #
      # The copy keeps the context, the egress policy and the transport
      # overrides. On the same provider it also keeps the provider options
      # (+api_key:+, +base_url:+, ...); +provider:+ switches to another
      # provider, whose options start from its own defaults. A model this
      # client took from the configuration is not passed on, so the copy
      # takes its own. Options given here win.
      #
      # @param options [Hash] New configuration options
      # @option options [String] :model Override the model
      # @option options [Symbol, String] :provider switch provider
      # @return [Client] A new client instance with merged configuration
      # @example Clone with different model
      #   gpt4_client = client.clone_with(model: 'gpt-4')
      #   gpt35_client = client.clone_with(model: 'gpt-3.5-turbo')
      # @example Switch provider, keeping the egress policy and timeouts
      #   claude = client.clone_with(provider: :anthropic, model: 'claude-sonnet-4-6')
      def clone_with(**options)
        target = options.delete(:provider) || provider_slug
        same = @provider && target.to_s == provider_slug.to_s
        base = { model: (@model unless @model_configured), egress_policy: @egress_policy, context: @context,
                 **@transport_options }.compact
        base[:assume_model_exists] = @assume_model_exists unless @assume_model_exists.nil?
        base = (same ? @provider_options : {}).merge(base)
        self.class.new(target, base.merge(options))
      end

      # Whether this client skips the model registry's capability checks
      # (+assume_model_exists: true+): a model the registry lists as lacking
      # structured output, or as a chat model when embedding, is sent the
      # request anyway. It survives {#with_provider} and {#clone_with}.
      # Unset, the context's +assume_model_exists+ decides.
      #
      # @return [Boolean]
      def assume_model_exists?
        (@assume_model_exists.nil? ? @context.configuration.assume_model_exists : @assume_model_exists) == true
      end

      # What the context's model registry knows about a model on this
      # client's provider.
      #
      # @param model [String, nil] defaults to the client's model
      # @return [ModelInfo, nil] nil for an unknown model
      def model_info(model = @model)
        model && @context.model_info(model, provider: provider_slug)
      end

      # @return [Symbol, nil] the slug of the current provider (+:openai+, ...)
      def provider_slug
        return nil unless @provider

        klass = @provider.class
        (klass.respond_to?(:slug) ? klass.slug : klass.name.split('::').last.downcase).to_sym
      end

      # Fetches attachment URLs for this client: checked against its
      # context's egress policy and its own (the ones in force when the
      # fetch happens, route +:attachment+), with its timeout. Its provider uses it for URLs
      # the protocol cannot pass on; {Chat#ask} uses it for a URL whose type
      # its name does not tell.
      #
      # @return [Attachment::Fetcher]
      def attachment_fetcher
        @attachment_fetcher ||= Attachment::Fetcher.new(
          policy: -> { egress_policies },
          timeout: -> { @transport_options[:timeout] || @context.configuration.transport.timeout },
          max_bytes: @context.configuration.attachment_max_bytes
        )
      end

      # Sends a chat request and returns the assistant {Message}, streamed
      # when a block is given. This is the {Message}-returning counterpart
      # of {#completion} and {#stream}, and what {Chat} sends through: the
      # egress policy and transport settings apply as they do there.
      #
      # @param params [Hash] as for {#completion}; keyword arguments are
      #   merged in
      # @param before_send [#call, nil] gets the rendered request body (a
      #   Hash) just before it is sent and returns the body to send. The
      #   egress policy is checked again against the model in that body.
      # @yield [StreamChunk] when given, the request is streamed
      # @return [Message]
      # @example
      #   reply = client.reply(messages: [Cosmos::Llm::Message.user('hi')])
      #   reply.text # => "Hello!"
      #
      # +split_think_tags: true+ moves +<think>...</think>+ spans in the
      # reply's text to thinking ({ThinkTags}), streamed chunks included.
      # It is not sent to the provider.
      def reply(params = {}, before_send: nil, **more, &block)
        ensure_provider!
        route = block ? :stream : :completion
        params, split = Client.take_split(params.merge(more))
        params = process_params(params)
        @context.use do
          check_egress!(route, params)
          hook = before_send && egress_checked(route, before_send)
          options = hook ? { before_send: hook } : {}
          instrumented(route, params) { provider_reply(params, options, split, &block) }
        end
      end

      # Removes the +split_think_tags+ option, which is ours, not the
      # provider's.
      #
      # @api private
      # @return [Array(Hash, Boolean)]
      def self.take_split(params)
        split = params[:split_think_tags] || params['split_think_tags']
        [params.except(:split_think_tags, 'split_think_tags'), split ? true : false]
      end

      # The assistant {Message} of a response object. A protocol without
      # +to_message+ (Cohere, Hugging Face) gives a text-only message.
      #
      # @api private
      def self.message_from(response, params)
        return response.to_message if response.respond_to?(:to_message)

        usage = response.respond_to?(:usage) ? response.usage : nil
        Message.new(role: :assistant, content: response.to_s,
                    meta: { usage: usage, model: params[:model] }.compact)
      end

      # Sets the reasoning for the next request (fluent interface): anything
      # {Reasoning.coerce} takes (+:high+, +4096+, +true+ for the model's
      # default, +false+ for none, +{effort:, budget:, display:}+). It is
      # fitted to the model's registry entry when sent, and a model known
      # not to reason raises {ConfigurationError}.
      #
      # @param setting [Object]
      # @return [Client] Returns self for method chaining
      # @example
      #   client.with_thinking(effort: :high).reply(messages: [Cosmos::Llm::Message.user('Prove it.')])
      def with_thinking(setting = :default, **options)
        @next_thinking = Reasoning.coerce(options.empty? ? setting : options)
        self
      end

      private

      # Streams, splitting think tags out of the chunks when asked.
      def split_stream(params, options, split, &block)
        return @provider.stream(params, **options, &block) unless split

        splitter = ThinkTags::Splitter.new
        yield_split = ->(chunk) { splitter.push(chunk).each { |c| block.call(c) unless c.empty? } }
        message = @provider.stream(params, **options, &yield_split)
        splitter.finish.each(&block)
        ThinkTags.split_message(message)
      end

      def process_params(opts = {})
        params = default_params.dup.merge(opts)

        # Apply fluent interface settings if present
        params[:temperature] = @next_temperature if @next_temperature
        params[:max_tokens] = @next_max_tokens if @next_max_tokens
        params[:tools] = @next_tools if @next_tools
        params[:tool_choice] = @next_tool_choice if @next_tool_choice
        params[:top_p] = @next_top_p if @next_top_p
        params[:stop] = @next_stop if @next_stop
        params[:provider] = provider_routing_hash if @next_provider_routing
        params[:response_format] = @next_schema.to_response_format if @next_schema
        params[:thinking] = @next_thinking if @next_thinking

        # Handle system message: a leading system message, which every
        # provider can lower (a top-level +system:+ is Anthropic's field
        # only, and other protocols reject it).
        if @next_system && Cosmos::Llm::Protocol.ir?(params[:messages])
          params[:messages] = [Cosmos::Llm::Message.system(@next_system), *params[:messages]]
        elsif @next_system
          params[:messages] = [{ role: 'system', content: @next_system }, *Array(params[:messages])]
        end

        # Clear one-time settings after use
        @next_temperature = nil
        @next_max_tokens = nil
        @next_tools = nil
        @next_tool_choice = nil
        @next_system = nil
        @next_top_p = nil
        @next_stop = nil
        @next_provider_routing = nil
        @next_schema = nil
        @next_thinking = nil

        lower_messages(params)
      end

      # Lowers {Message} values to chat-completions hashes for a provider
      # whose protocol does not lower them itself (Cohere, Hugging Face).
      #
      # @param params [Hash]
      # @return [Hash]
      def lower_messages(params)
        return params unless Cosmos::Llm::Protocol.ir?(params[:messages])
        return params if @provider.class.respond_to?(:renders_messages?) && @provider.class.renders_messages?

        slug = @provider.class.respond_to?(:slug) ? @provider.class.slug : nil
        protocol = Cosmos::Llm::Protocols::ChatCompletions
        params.merge(messages: protocol.render(params[:messages], provider: slug, model: params[:model]))
      end

      def provider_reply(params, options, split, &block)
        return split_stream(params, options, split, &block) if block

        message = Client.message_from(@provider.completion(params, **options), params)
        split ? ThinkTags.split_message(message) : message
      end

      # Sends +request+ and +usage+ events for the provider call in the block.
      def instrumented(operation, params, &) = Instrumentation.request(operation, provider_slug, params, &)

      # Removes the +egress_policy+ option, so it is not passed to the provider.
      #
      # @param options [Hash]
      # @return [Cosmos::Llm::Egress::Policy]
      def take_egress_policy(options)
        Egress::Policy.coerce(options.delete(:egress_policy) || options.delete('egress_policy'))
      end

      # Removes the +context+ option; defaults to the current context.
      def take_context(options)
        context = options.delete(:context) || options.delete('context') || Cosmos::Llm.current_context
        return context if context.is_a?(ConfigContext)

        raise ArgumentError, "context: must be a Cosmos::Llm::ConfigContext, not #{context.inspect}"
      end

      # Builds the provider in this client's context, so its configured key
      # and base URL are the context's, and takes the configured default
      # model when the client has none of its own.
      def build_provider(provider_name)
        klass = Cosmos::Llm::Providers.provider_class_for(provider_name)
        @provider = @context.use { klass.new(**(@provider_options || {})) }
        if @model.nil? || @model_configured
          @model = configured_option(:model)
          @model_configured = !@model.nil?
        end
        apply_transport
      end

      # An option of the provider's section in this client's context.
      def configured_option(option)
        key = @provider.class.respond_to?(:config_key) ? @provider.class.config_key : provider_slug
        @context.configuration.provider_option(key, option)
      end

      # The context's policy, then this client's.
      def egress_policies = [@context.configuration.egress_policy, @egress_policy]

      # Removes the transport options, so they are not passed to the provider.
      #
      # @param options [Hash]
      # @return [Hash{Symbol => Object}]
      def take_transport_options(options)
        keys = options.keys.select { |k| Transport::OPTION_KEYS.include?(k.to_sym) }
        keys.to_h { |k| [k.to_sym, options.delete(k)] }
      end

      def apply_transport
        @provider.transport = @transport_options if @provider.respond_to?(:transport=)
        @provider.assume_model_exists = @assume_model_exists if @provider.respond_to?(:assume_model_exists=)
        @provider.attachment_fetcher = attachment_fetcher if @provider.respond_to?(:attachment_fetcher=)
      end

      # Removes +key+ (string and symbol), so it is not passed to the
      # provider, and returns its value (the string key's when both are set).
      def take_option(options, key)
        [key.to_s, key].select { |k| options.key?(k) }.map { |k| options.delete(k) }.first
      end

      # Raises {Cosmos::Llm::Egress::DeniedError} unless the egress policy
      # allows this request.
      #
      # @param route [Symbol]
      # @param params [Hash] the processed request parameters
      def check_egress!(route, params)
        check_policies!(route, params[:model] || params['model'])
      end

      def check_policies!(route, model)
        egress_policies.each { |policy| Egress.check!(policy, @provider, route, model) }
      end

      # Wraps a +before_send+ hook so the body it returns is checked against
      # the egress policy, which a changed +model+ could otherwise slip past.
      def egress_checked(route, hook)
        lambda do |body|
          out = hook.call(body)
          out = body unless out.is_a?(Hash)
          check_egress!(route, out)
          out
        end
      end

      # Normalizes the pending routing preference to the hash the API expects
      #
      # @return [Hash] the `provider` block
      def provider_routing_hash
        routing = @next_provider_routing
        routing.respond_to?(:to_h) ? routing.to_h : routing
      end

      # Ensures provider is initialized before making requests
      #
      # @raise [RuntimeError] If provider is not set
      def ensure_provider!
        return if @provider

        available = Cosmos::Llm::Providers.available_providers.join(', ')
        raise RuntimeError,
              "No provider set. Please set a provider first.\n\n" \
              "Available providers: #{available}\n\n" \
              "Example: client.with_provider(:openai).complete('Hello')"
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
