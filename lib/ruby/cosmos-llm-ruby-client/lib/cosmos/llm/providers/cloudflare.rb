# frozen_string_literal: true

require 'cosmos/llm/provider'
require 'cosmos/llm/protocols/workers_ai'

module Cosmos
  module Llm
    module Providers
      # Cloudflare Workers AI, over its REST API.
      #
      # Chat, streaming and embeddings use Workers AI's OpenAI-compatible
      # endpoints (+.../ai/v1/chat/completions+, +.../ai/v1/embeddings+) with
      # +@cf/...+ model ids. {#extract} calls an extraction model, Clairic by
      # default, on the native +.../ai/run/<model>+ route.
      #
      # Requests are per account: the account id is +account_id:+, then the
      # +cloudflare+ configuration entry's +account_id+, then
      # +CLOUDFLARE_ACCOUNT_ID+. The API token is +api_key:+, then the
      # configured key, then +CLOUDFLARE_API_TOKEN+, then
      # +CLOUDFLARE_AUTH_TOKEN+.
      #
      # +base_url:+ (or +CLOUDFLARE_AI_BASE_URL+) replaces the
      # OpenAI-compatible root, for AI Gateway
      # (+https://gateway.ai.cloudflare.com/v1/<account>/<gateway>/workers-ai/v1+);
      # the run route is that root without its trailing +/v1+.
      #
      # Workers AI has no OpenAI-style model list, so +models+ is not offered.
      #
      # @example Chat
      #   cf = Cosmos::Llm::Providers::Cloudflare.new(account_id: 'abc123')
      #   cf.completion(model: '@cf/meta/llama-3.3-70b-instruct-fp8-fast',
      #                 messages: [{ role: 'user', content: 'Hi' }]).text
      # @example Extraction with Clairic
      #   x = cf.extract(state: 'Paid $12.40 on 3 May', fields: { amount: { type: 'number' } })
      #   x[:amount] # => 12.4
      class Cloudflare < Cosmos::Llm::Provider
        BASE_URL_TEMPLATE = 'https://api.cloudflare.com/client/v4/accounts/%s/ai/v1'

        # The extraction model {#extract} uses when none is given.
        DEFAULT_EXTRACTION_MODEL = 'clairic'

        api_key_env 'CLOUDFLARE_API_TOKEN'
        base_url_env 'CLOUDFLARE_AI_BASE_URL'
        config_option :account_id
        protocol :workers_ai, Protocols::WorkersAi
        omit_operations :models

        # @return [String, nil] the Cloudflare account id
        attr_reader :account_id

        # @param api_key [String, nil]
        # @param account_id [String, nil]
        # @param base_url [String, nil] the OpenAI-compatible root
        def initialize(api_key: nil, account_id: nil, base_url: nil)
          super(api_key: api_key, base_url: base_url)
          @account_id = account_id || configured(:account_id) || ENV.fetch('CLOUDFLARE_ACCOUNT_ID', nil)
          @base_url ||= format(BASE_URL_TEMPLATE, @account_id) if @account_id
        end

        # The configured key, else +CLOUDFLARE_API_TOKEN+, else
        # +CLOUDFLARE_AUTH_TOKEN+ (the name Cloudflare's Workers AI examples
        # use).
        #
        # @return [String, nil]
        def default_api_key
          super || ENV.fetch('CLOUDFLARE_AUTH_TOKEN', nil)
        end

        # Runs an extraction model and returns one typed answer per field.
        #
        # +fields+ maps a field name to its spec: +type:+ (+text+, +number+,
        # +date+, +time+, +datetime+, +duration+, +boolean+, +enum+,
        # +object+, +list+, +compute+, +estimate+, +forecast+) and that
        # type's options (+instructions:+, +nullable:+, +unit:+,
        # +decimals:+, +enum:+, +items:+, +min:+ / +max:+ ...). Specs are
        # sent as given; Cloudflare rejects keys a type does not take.
        #
        # @param fields [Hash] at least one field
        # @param state [String, nil] the text to read; required unless
        #   +images+ or +documents+ are given
        # @param model [String] +clairic+ or a full +@cf/...+ id
        # @param options [Hash] +images:+, +documents:+, +reference_date:+,
        #   +options:+, and any other top-level key of the request body
        # @return [Extraction]
        # @raise [ArgumentError] for no fields, or nothing to read
        # @raise [ConfigurationError] when no account id is known
        def extract(fields:, state: nil, model: DEFAULT_EXTRACTION_MODEL, **options)
          check_extract_args!(fields, state, options)
          protocol = protocol_for(model, operation: :chat)
          body = protocol.render_extract(model: model, fields: fields, state: state, **options)
          response = post_extract(protocol.extract_path(model), finalize_body(:extract, body, nil))
          handle_response(response, protocol) { |b| protocol.parse_extract(b, model: model, provider: slug) }
        rescue Error => e
          raise e.attribute_to(slug)
        end

        # @return [String] the root of the native +run/<model>+ route
        def run_base_url = base_url_for(nil).sub(%r{/v1/?\z}, '')

        private

        def base_url_for(_model)
          @base_url || raise(ConfigurationError,
                             'Cloudflare needs an account id: pass account_id:, set it in the cloudflare ' \
                             'configuration, or set CLOUDFLARE_ACCOUNT_ID')
        end

        def post_extract(path, body)
          connection(run_base_url).post(endpoint(:extract, path, {})) do |req|
            req.headers.merge!(headers(:extract))
            req.body = body
          end
        end

        def check_extract_args!(fields, state, options)
          raise ArgumentError, 'fields: must be a non-empty Hash' unless fields.is_a?(Hash) && !fields.empty?
          return unless state.to_s.empty? && Array(options[:images]).empty? && Array(options[:documents]).empty?

          raise ArgumentError, 'extract needs state:, images: or documents:'
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
