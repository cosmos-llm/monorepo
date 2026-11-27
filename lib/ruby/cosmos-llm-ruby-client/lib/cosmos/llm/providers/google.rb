# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/gemini'

module Cosmos
  module Llm
    module Providers
      # Google Gemini, over +generateContent+ ({Protocols::Gemini}).
      #
      # The key goes in the +key+ query parameter (+google+ configuration
      # entry or +GOOGLE_API_KEY+). The model list is a fixed one.
      #
      # @example
      #   provider = Cosmos::Llm::Providers::Google.new(api_key: 'your-api-key')
      #   provider.completion(model: 'gemini-2.5-flash', messages: [{ role: 'user', content: 'Hi' }]).text
      class Google < Cosmos::Llm::Provider
        BASE_URL = 'https://generativelanguage.googleapis.com'

        api_key_env 'GOOGLE_API_KEY'
        protocol :gemini, Protocols::Gemini
        legacy_constants 'Google'

        # @return [Array<String>] the Gemini models offered
        def models
          # Google doesn't provide a public models API, so return hardcoded list
          [
            'gemini-1.5-flash',
            'gemini-1.5-flash-001',
            'gemini-1.5-flash-002',
            'gemini-1.5-flash-8b',
            'gemini-1.5-flash-8b-001',
            'gemini-1.5-flash-8b-latest',
            'gemini-1.5-flash-latest',
            'gemini-1.5-pro',
            'gemini-1.5-pro-001',
            'gemini-1.5-pro-002',
            'gemini-1.5-pro-latest',
            'gemini-2.0-flash',
            'gemini-2.0-flash-001',
            'gemini-2.0-flash-exp',
            'gemini-2.0-flash-lite',
            'gemini-2.0-flash-lite-001',
            'gemini-2.0-flash-live-001',
            'gemini-2.0-flash-preview-image-generation',
            'gemini-2.5-flash',
            'gemini-2.5-flash-exp-native-audio-thinking-dialog',
            'gemini-2.5-flash-lite',
            'gemini-2.5-flash-lite-06-17',
            'gemini-2.5-flash-preview-05-20',
            'gemini-2.5-flash-preview-native-audio-dialog',
            'gemini-2.5-flash-preview-tts',
            'gemini-2.5-pro',
            'gemini-2.5-pro-preview-tts',
            'gemini-live-2.5-flash-preview',
            'text-embedding-004',
            'text-multilingual-embedding-002'
          ]
        end

        private

        def headers(_operation) = {}

        def query_params(_operation) = { 'key' => @api_key }
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
