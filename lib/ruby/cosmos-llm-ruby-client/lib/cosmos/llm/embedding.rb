# frozen_string_literal: true

require 'cosmos/llm/usage'

module Cosmos
  module Llm
    # The result of an embedding request, as data.
    #
    # - +vectors+: one vector (an Array of Floats) per input, in input
    #   order. A single String input gives a list of one; {#vector} is the
    #   first. Providers that return entries out of order are sorted by
    #   their +index+ before this is built.
    # - +model+: the model that answered, as the response names it, else
    #   the one asked for.
    # - +provider+: the provider slug.
    # - +usage+: a {Usage} (input tokens, a charged cost when the provider
    #   reports one), or nil when the provider reports nothing.
    #
    # The Rust client has no embeddings call yet, so this has no Rust
    # counterpart; the shape is +{vectors, model, provider, usage}+ with nil
    # fields left out of {#to_h}.
    #
    # @example
    #   e = Cosmos::Llm.embed(%w[cat dog], provider: :openai, model: 'text-embedding-3-small')
    #   e.vectors.size # => 2
    #   e.dimensions   # => 1536
    #   e.tokens       # => 2
    Embedding = Data.define(:vectors, :model, :provider, :usage) do
      def initialize(vectors:, model: nil, provider: nil, usage: nil)
        usage = Usage.coerce(usage) unless usage.nil?
        super(vectors: Array(vectors).map { |v| Array(v).freeze }.freeze, model: model&.to_s,
              provider: provider&.to_s, usage: usage)
      end

      # @param hash [Hash] string or symbol keys
      # @return [Embedding]
      def self.from_h(hash)
        get = ->(k) { hash.fetch(k.to_s) { hash[k] } }
        new(vectors: get[:vectors] || [], model: get[:model], provider: get[:provider], usage: get[:usage])
      end

      # @return [Array<Float>, nil] the first vector
      def vector = vectors.first

      # @return [Integer] how many vectors
      def size = vectors.size

      # @return [Integer, nil] the length of the vectors
      def dimensions = vector&.size

      # @return [Integer, nil] input tokens, when reported
      def tokens = usage&.prompt_tokens

      # @return [Float, nil] what the provider charged, when it says
      def cost = usage&.cost

      # @return [Hash] string keys, nil fields left out
      def to_h
        { 'vectors' => vectors.map(&:dup), 'model' => model, 'provider' => provider,
          'usage' => usage&.to_h }.compact
      end
    end

    # What every protocol's embedding response class includes: the
    # +embeddings+ it reads, plus {#to_embedding}.
    #
    # @api private
    module EmbeddingResult
      # @return [Usage, nil] the usage the response reports
      def usage = nil

      # @return [String, nil] the model the response names
      def response_model = nil

      # @return [Array<Float>, nil] the first vector
      def to_a = embedding

      # @param model [String, nil] the model asked for, used when the
      #   response names none
      # @param provider [String, nil]
      # @return [Embedding]
      def to_embedding(model: nil, provider: nil)
        Embedding.new(vectors: embeddings, model: response_model || model, provider: provider, usage: usage)
      end
    end
  end
end
