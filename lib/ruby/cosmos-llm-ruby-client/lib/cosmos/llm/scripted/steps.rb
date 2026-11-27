# frozen_string_literal: true

require 'cosmos/llm/stream_chunk'

module Cosmos
  module Llm
    module Scripted
      # Stream chunks sent as they are. On the non-streaming path they are
      # added up the way {Provider#stream} adds up a real stream.
      Chunks = Data.define(:chunks) do
        def initialize(chunks:)
          list = Array(chunks).map { |c| c.is_a?(StreamChunk) ? c : StreamChunk.from_h(c) }
          super(chunks: list.freeze)
        end

        # @return [Hash] +{ 'type' => 'chunks', 'chunks' => [...] }+
        def to_h = { 'type' => 'chunks', 'chunks' => chunks.map(&:to_h) }
      end

      # A request that fails.
      #
      # - +error+: the {Cosmos::Llm::Error} subclass to raise, or an
      #   exception to raise as it is;
      # - +message+: the error message;
      # - +after+: a reply ({Message} or {Chunks}) that streams before the
      #   error. Without one the request fails before anything arrives, so a
      #   retryable error is retried as the transport would retry it.
      # - +retry_after+: seconds the "provider" asks the client to wait;
      # - +status+: an HTTP status, for a {ServerError}.
      Fail = Data.define(:error, :message, :after, :retry_after, :status) do
        def initialize(error:, message: nil, after: nil, retry_after: nil, status: nil)
          super(error: error, message: message, after: after && Scripted.step(after), retry_after: retry_after,
                status: status)
        end

        # @return [Exception] the error to raise
        def build
          return error if error.is_a?(Exception)

          exception = error.new(message || "scripted #{error.name.split('::').last}")
          Scripted.annotate(exception, retry_after: retry_after, status: status)
        end

        # @return [Boolean] whether part of a reply streams first
        def mid_stream? = !after.nil?

        # @return [Hash] +{ 'type' => 'error', 'error' => class name, ... }+
        def to_h
          klass = error.is_a?(Exception) ? error.class : error
          { 'type' => 'error', 'error' => klass.name, 'message' => message || (error.message if error.is_a?(Exception)),
            'after' => after&.to_h, 'retry_after' => retry_after, 'status' => status }.compact
        end
      end
    end
  end
end
