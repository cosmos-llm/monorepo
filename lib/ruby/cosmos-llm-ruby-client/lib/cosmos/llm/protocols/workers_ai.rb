# frozen_string_literal: true

require 'cosmos/llm/protocols/chat_completions'
require 'cosmos/llm/extraction'

module Cosmos
  module Llm
    module Protocols
      # Cloudflare Workers AI.
      #
      # Chat and embeddings go to Workers AI's OpenAI-compatible endpoints
      # and are {ChatCompletions} unchanged. Extraction models (Clairic) go
      # to the native +run/<model>+ route, whose body is a +state+ and typed
      # +fields+ rather than messages; {#render_extract} and
      # {#parse_extract} handle those.
      #
      # Cloudflare's REST API reports failures in an envelope,
      # +{"success": false, "errors": [{"code": 10000, "message": "..."}]}+,
      # which {#error_text} reads alongside OpenAI's +error.message+.
      class WorkersAi < ChatCompletions
        PROTOCOL = 'Workers AI'

        def self.label = PROTOCOL

        # Workers AI model ids live under +@cf/<author>/+; a bare extraction
        # model name is Cloudflare's own.
        EXTRACTION_NAMESPACE = '@cf/cloudflare/'

        # The request body for an extraction. Keys left nil are not sent.
        #
        # @param model [String] +clairic+ or +@cf/cloudflare/clairic+
        # @param fields [Hash] field name => field spec (+type:+ and the
        #   type's options), sent as given
        # @param state [String, nil] the text to extract from
        # @param images [Array<String, Hash>, nil] data URLs, or
        #   +{content_type:, base64:}+ objects
        # @param documents [Array<String, Hash>, nil] PDFs, as for +images+
        # @param reference_date [String, Date, nil] anchors dates written
        #   without a year
        # @param options [Hash, nil] +include_quantiles+, +return_state_text+
        # @param extra [Hash] any other top-level key, sent as given
        # @return [Hash]
        def render_extract(model:, fields:, state: nil, images: nil, documents: nil, reference_date: nil, # rubocop:disable Metrics/ParameterLists
                           options: nil, **extra)
          body = { 'model' => model, 'state' => state, 'fields' => stringify(fields), 'images' => images,
                   'documents' => documents, 'reference_date' => reference_date&.to_s,
                   'options' => options && stringify(options) }
          body.merge(stringify(extra)).compact
        end

        # @param model [String]
        # @return [String] +run/@cf/cloudflare/clairic+ for +clairic+
        def extract_path(model)
          id = model.to_s
          id = "#{EXTRACTION_NAMESPACE}#{id}" unless id.start_with?('@')
          "run/#{id}"
        end

        # Reads an extraction response, unwrapping Cloudflare's +result+
        # envelope when there is one.
        #
        # @param body [Hash, String]
        # @param model [String, nil] the model asked for
        # @param provider [String, nil]
        # @return [Extraction]
        def parse_extract(body, model: nil, provider: nil)
          body = ProtocolErrors.parse_body(body)
          body = body['result'] if body.is_a?(Hash) && body['result'].is_a?(Hash)
          raise APIError, "Unexpected extraction response: #{body.inspect[0, 200]}" unless body.is_a?(Hash)

          Extraction.new(answers: body['answers'] || {}, model: body['model'] || model, provider: provider,
                         usage: extraction_usage(body['usage']), truncated: body['truncated'],
                         state_text: body['state_text'])
        end

        # OpenAI's +error.message+, else the messages in Cloudflare's
        # +errors+ list.
        def error_text(body)
          super || cloudflare_errors(body)
        end

        private

        def cloudflare_errors(body)
          errors = body['errors']
          return nil unless errors.is_a?(Array) && !errors.empty?

          errors.map { |e| e.is_a?(Hash) ? [e['code'], e['message']].compact.join(': ') : e.to_s }.join('; ')
        end

        # Clairic reports +input_tokens+ (every pass, retries included) and
        # +output_tokens+.
        def extraction_usage(raw)
          return nil unless raw.is_a?(Hash)

          Usage.new(prompt_tokens: raw['input_tokens'], completion_tokens: raw['output_tokens'])
        end

        def stringify(value)
          case value
          when Hash then value.to_h { |k, v| [k.to_s, stringify(v)] }
          when Array then value.map { |v| stringify(v) }
          else value
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
