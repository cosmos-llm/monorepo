# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    # Tool helpers (see +cosmos/llm/tool.rb+).
    module Tool
      # Builds the content blocks a tool returns for a multimodal result.
      # Return one (or an Array of them, with Strings for text) from a
      # handler; {Outcome.from} keeps them as they are, and the client's
      # protocol lowers them inside the tool result.
      #
      # @example A chart as the result
      #   execute { |params| ['Here is the chart.', Tool.image(render_png(params), media_type: 'image/png')] }
      # @example A file from disk
      #   execute { |path:| Tool.attachment(path) }
      module Attachment
        # Media types by file extension.
        MEDIA_TYPES = {
          'png' => 'image/png', 'jpg' => 'image/jpeg', 'jpeg' => 'image/jpeg', 'gif' => 'image/gif',
          'webp' => 'image/webp', 'pdf' => 'application/pdf', 'txt' => 'text/plain', 'md' => 'text/markdown',
          'csv' => 'text/csv', 'html' => 'text/html', 'json' => 'application/json'
        }.freeze

        # @param path [String]
        # @return [String, nil]
        def self.media_type_for(path)
          MEDIA_TYPES[File.extname(path.to_s).delete_prefix('.').downcase]
        end
      end

      class << self
        # An image block from bytes.
        #
        # @param bytes [String] the raw image
        # @param media_type [String] e.g. +image/png+
        # @return [Cosmos::Llm::Block::Image]
        def image(bytes, media_type:)
          Cosmos::Llm::Block::Image.base64(media_type, bytes)
        end

        # An image block that points at a URL.
        #
        # @param url [String]
        # @return [Cosmos::Llm::Block::Image]
        def image_url(url) = Cosmos::Llm::Block::Image.url(url)

        # A document block from bytes (a PDF, plain text).
        #
        # @param bytes [String]
        # @param media_type [String]
        # @return [Cosmos::Llm::Block::Document]
        def document(bytes, media_type:)
          source = Cosmos::Llm::Block::Source.base64(media_type, [bytes].pack('m0'))
          Cosmos::Llm::Block::Document.new(source: source, mime_type: media_type)
        end

        # A block for a file: an image for +image/*+ media types, a document
        # otherwise. The media type comes from the extension unless given.
        #
        # @param path [String]
        # @param media_type [String, nil]
        # @return [Cosmos::Llm::Block::Image, Cosmos::Llm::Block::Document]
        # @raise [ArgumentError] when the media type is unknown
        def attachment(path, media_type: nil)
          type = media_type || Attachment.media_type_for(path)
          raise ArgumentError, "unknown media type for #{path}; pass media_type:" unless type

          bytes = File.binread(path)
          type.start_with?('image/') ? image(bytes, media_type: type) : document(bytes, media_type: type)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
