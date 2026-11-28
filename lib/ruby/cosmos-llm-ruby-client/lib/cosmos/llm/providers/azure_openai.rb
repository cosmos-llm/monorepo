# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/chat_completions'

module Cosmos
  module Llm
    module Providers
      # Azure OpenAI, which speaks OpenAI chat completions with Azure's
      # addressing.
      #
      # The base URL names the resource and the deployment (the +model+),
      # every request carries +?api-version=+, the key goes in an +api-key+
      # header, and the body has no +model+ field. The model list is a fixed
      # one, since deployments are per resource.
      #
      # @example
      #   provider = Cosmos::Llm::Providers::AzureOpenai.new(resource_name: 'my-resource')
      #   provider.completion(model: 'gpt-4o', messages: [{ role: 'user', content: 'Hi' }]).text
      class AzureOpenai < Cosmos::Llm::Provider
        BASE_URL_TEMPLATE = 'https://%s.openai.azure.com/openai/deployments/%s'

        api_key_env 'AZURE_OPENAI_API_KEY'
        config_key :azure_openai
        config_option :resource_name
        config_option :api_version
        protocol :chat_completions, Protocols::ChatCompletions
        legacy_constants 'AzureOpenai'

        # @return [String, nil] the Azure resource name
        # @return [String] the API version sent with every request
        attr_accessor :resource_name, :api_version

        # @param api_key [String, nil]
        # @param resource_name [String, nil] defaults to the configured
        #   +resource_name+, else +ENV['AZURE_OPENAI_RESOURCE_NAME']+
        # @param api_version [String, nil] defaults to the configured
        #   +api_version+, else +2024-02-01+
        # @param base_url [String, nil] the deployments root, for a gateway
        #   in front of Azure (+https://gw.example/openai/deployments+); the
        #   deployment (the model) is appended. Defaults to the
        #   +azure_openai+ configuration entry's +base_url+
        #   (+CLLM__AZURE_OPENAI__BASE_URL+), else the resource's own URL.
        def initialize(api_key: nil, resource_name: nil, api_version: nil, base_url: nil)
          super(api_key: api_key, base_url: base_url)
          @resource_name = resource_name || configured(:resource_name) || ENV.fetch('AZURE_OPENAI_RESOURCE_NAME', nil)
          @api_version = api_version || configured(:api_version) || '2024-02-01'
        end

        # @return [Array<String>] the models Azure OpenAI offers
        def models
          # Azure OpenAI doesn't have a public models endpoint, return hardcoded list
          [
            # GPT-5 series
            'gpt-5',
            'gpt-5-mini',
            'gpt-5-nano',
            'gpt-5-chat',
            'gpt-5-codex',
            'gpt-5-pro',
            # GPT-4.1 series
            'gpt-4.1',
            'gpt-4.1-mini',
            'gpt-4.1-nano',
            # GPT-4o series
            'gpt-4o',
            'gpt-4o-mini',
            'gpt-4o-audio-preview',
            'gpt-4o-mini-audio-preview',
            'gpt-4o-realtime-preview',
            'gpt-4o-mini-realtime-preview',
            'gpt-4o-transcribe',
            'gpt-4o-mini-transcribe',
            'gpt-4o-mini-tts',
            # GPT-4 Turbo
            'gpt-4-turbo',
            # GPT-4
            'gpt-4',
            'gpt-4-32k',
            # GPT-3.5
            'gpt-3.5-turbo',
            'gpt-35-turbo',
            'gpt-35-turbo-instruct',
            # O-series
            'o3',
            'o3-mini',
            'o3-pro',
            'o4-mini',
            'o1',
            'o1-mini',
            'o1-preview',
            'codex-mini',
            # Embeddings
            'text-embedding-ada-002',
            'text-embedding-3-small',
            'text-embedding-3-large',
            # Audio
            'whisper',
            'gpt-4o-transcribe',
            'gpt-4o-mini-transcribe',
            'tts',
            'tts-hd',
            'gpt-4o-mini-tts',
            # Image generation
            'dall-e-3',
            'gpt-image-1',
            'gpt-image-1-mini',
            # Video generation
            'sora',
            # Other
            'model-router',
            'computer-use-preview',
            'gpt-oss-120b',
            'gpt-oss-20b'
          ]
        end

        private

        def base_url_for(model)
          @base_url ? "#{@base_url.to_s.chomp('/')}/#{model}" : format(BASE_URL_TEMPLATE, @resource_name, model)
        end

        def headers(_operation) = { 'api-key' => @api_key }

        def query_params(_operation) = { 'api-version' => @api_version }

        # The deployment in the URL names the model.
        def finalize_body(_operation, body, _request) = body.except('model', :model)
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
