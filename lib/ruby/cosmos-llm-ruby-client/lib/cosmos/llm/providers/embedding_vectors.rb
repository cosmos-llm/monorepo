# frozen_string_literal: true

module Cosmos
  module Llm
    module Providers
      # Reads every vector from an OpenAI-style embeddings payload.
      #
      # These APIs return +{ "data" => [{ "index" => 0, "embedding" => [...] }, ...] }+,
      # one entry per input. Entries are returned in input order, using +index+
      # when the provider sends it.
      module EmbeddingVectors
        # @param data [Hash] the parsed response body
        # @return [Array<Array<Float>>] one vector per input, in input order
        def self.from_data(data)
          Array(data['data'])
            .each_with_index
            .sort_by { |entry, position| [entry['index'] || position, position] }
            .map { |entry, _| entry['embedding'] }
        end
      end
    end
  end
end
