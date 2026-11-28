# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/chat_completions'

module Cosmos
  module Llm
    module Providers
      # Any server that speaks OpenAI chat completions at a base URL you
      # give: vLLM, llama.cpp, LM Studio, LiteLLM, a company gateway.
      # Registered as +:openai_compatible+.
      #
      # Chat, streaming, embeddings and the model list go through
      # {Protocols::ChatCompletions}, relative to +base_url+ (so
      # +http://host:8000/v1+ sends chat to +http://host:8000/v1/chat/completions+).
      #
      # - +base_url:+ is required: given here, or the +base_url+ of the
      #   +openai_compatible+ configuration entry (+CLLM__OPENAI_COMPATIBLE__BASE_URL+).
      # - +api_key:+ is optional (+CLLM__OPENAI_COMPATIBLE__API_KEY+). Without
      #   one no +Authorization+ header is sent.
      # - +headers:+ are added to every request (a gateway's own auth or
      #   routing headers); they win over the bearer header.
      # - +stream_usage: false+ stops streams asking for a usage chunk
      #   (+stream_options+), for a server that rejects the field.
      #
      # The model registry has no entries for these servers, so capability
      # checks give every model the benefit of the doubt, and costs are nil
      # unless you register prices ({ModelRegistry#register}).
      #
      # @example vLLM
      #   client = Cosmos::Llm.new(:openai_compatible, base_url: 'http://localhost:8000/v1',
      #                                                model: 'meta-llama/Llama-3.1-8B-Instruct')
      #   client.reply(messages: [Cosmos::Llm::Message.user('hi')]).text
      class OpenAICompatible < Cosmos::Llm::Provider
        config_key :openai_compatible
        protocol :chat_completions, Protocols::ChatCompletions

        # @return [String]
        def self.slug = 'openai_compatible'

        # Empty: the model list depends on the base URL, so the class-wide
        # list (cached per class by {Base.models}, and swept by
        # {Providers.model_ids}) would be wrong, and would contact a local
        # server nobody asked for. Ask an instance instead:
        # +Cosmos::Llm.models(:ollama)+ or +provider.models+.
        #
        # @return [Array<String>]
        def self.models = []

        # @return [Hash{String => String}] headers sent with every request
        attr_reader :extra_headers

        # @param base_url [String, nil]
        # @param api_key [String, nil]
        # @param headers [Hash]
        # @param stream_usage [Boolean]
        # @raise [ConfigurationError] when no base URL is given or configured
        def initialize(base_url: nil, api_key: nil, headers: {}, stream_usage: true)
          super(api_key: api_key, base_url: base_url)
          if @base_url.nil? || @base_url.to_s.strip.empty?
            raise ConfigurationError,
                  "#{self.class.slug} needs a base URL: pass base_url: or set " \
                  "CLLM__#{self.class.config_key.to_s.upcase}__BASE_URL"
          end

          @extra_headers = headers.to_h { |k, v| [k.to_s, v.to_s] }.freeze
          @stream_usage = stream_usage
        end

        # Only the configured key: there is no provider-wide key variable.
        #
        # @return [String, nil]
        def default_api_key = configured_api_key

        private

        def headers(_operation)
          auth = @api_key.nil? || @api_key.to_s.empty? ? {} : { 'Authorization' => "Bearer #{@api_key}" }
          auth.merge(@extra_headers)
        end

        def protocol_instance(name)
          @protocols[name] ||= Protocols::ChatCompletions.new(stream_usage: @stream_usage)
        end
      end

      # A local Ollama server, through its OpenAI-compatible API. A preset
      # of {OpenAICompatible} whose base URL defaults to
      # +http://localhost:11434/v1+ (+CLLM__OLLAMA__BASE_URL+ or
      # +base_url:+ for another host). Registered as +:ollama+. No key is
      # needed.
      #
      # An egress allowlist must name the base URL, as for any provider:
      # +Policy.allowlist.allow_base_url('http://localhost:11434/v1')+.
      #
      # @example
      #   chat = Cosmos::Llm.chat(provider: :ollama, model: 'llama3.2')
      #   chat.ask('Why is the sky blue?').text
      #   Cosmos::Llm.embed('hello', provider: :ollama, model: 'nomic-embed-text').vector
      class Ollama < OpenAICompatible
        BASE_URL = 'http://localhost:11434/v1'

        config_key :ollama

        # @return [String]
        def self.slug = 'ollama'
      end
    end
  end
end
