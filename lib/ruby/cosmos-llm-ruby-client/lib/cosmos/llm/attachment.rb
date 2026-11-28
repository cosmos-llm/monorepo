# frozen_string_literal: true

require 'pathname'
require 'cosmos/llm/block'
require 'cosmos/llm/errors'

module Cosmos
  module Llm
    # A file sent to the model with a message: the front end that lowers a
    # path, an IO, a URL, a +data:+ URL or raw bytes to an image, document
    # or audio block ({Block}).
    #
    # It is data only: +mime_type+, +filename+, and one of +data+ (the raw
    # bytes), +url+ (a URL the provider may fetch itself) or +file_id+ (a
    # file already uploaded to the provider). {#to_block} lowers it; the
    # block is what a {Message} holds and what is persisted.
    #
    # {.from} is the usual entry point, and what +Chat#ask(text, with:)+
    # calls for each attachment:
    #
    # - a +Pathname+, or a String that is not a URL: a file, read now;
    # - a String starting +http://+ or +https://+, or a +URI+: kept as a URL,
    #   so a provider that fetches URLs itself gets it as is. The client
    #   fetches it (under its egress policy) only when the provider cannot,
    #   or when its type cannot be told from the URL;
    # - a +data:+ URL: decoded;
    # - a String in binary encoding (+File.binread+, +"..".b+): raw bytes;
    # - an IO (anything with +read+): read now; +path+ names it when it has one;
    # - a Hash with +path:+, +url:+, +data:+ (bytes) or +file_id:+, plus
    #   +mime_type:+ and +filename:+;
    # - an {Attachment}, or a block, as it is.
    #
    # The MIME type is +mime_type:+ when given, else detected from the
    # bytes, then the file name ({MimeType}). Images become {Block::Image},
    # audio {Block::Audio}, and everything else, video and text included,
    # {Block::Document}. Text and other types a provider cannot take are
    # turned into text, when sent, by {Converters}.
    #
    # @example
    #   Cosmos::Llm::Attachment.from('shot.png')                       # => Block::Image
    #   Cosmos::Llm::Attachment.from('https://example.com/spec.pdf')   # => Block::Document (by URL)
    #   Cosmos::Llm::Attachment.from(png_bytes.b, filename: 'chart.png')
    #   Cosmos::Llm::Attachment.from(StringIO.new(csv), mime_type: 'text/csv', filename: 'rows.csv')
    Attachment = Data.define(:mime_type, :filename, :data, :url, :file_id) do
      def initialize(mime_type: nil, filename: nil, data: nil, url: nil, file_id: nil)
        given = [data, url, file_id].compact
        raise ArgumentError, 'an attachment needs exactly one of data:, url: or file_id:' unless given.size == 1

        super(mime_type: Attachment::MimeType.normalize(mime_type), filename: filename&.to_s,
              data: data&.b&.freeze, url: url&.to_s, file_id: file_id&.to_s)
      end

      # @return [Symbol] +:image+, +:audio+, +:video+, +:pdf+, +:text+,
      #   +:document+ (Office and similar) or +:unknown+
      def type
        m = Attachment::MimeType
        %i[image audio video pdf text document].find { |t| m.public_send(:"#{t}?", mime_type) } || :unknown
      end

      # @!method image?
      # @!method audio?
      # @!method video?
      # @!method pdf?
      # @!method text?
      # @!method document?
      %i[image audio video pdf text document].each do |kind|
        define_method(:"#{kind}?") { type == kind }
      end

      # @return [Boolean] whether the bytes are here (not a URL or file id)
      def inline? = !data.nil?

      # @return [String, nil] the bytes as UTF-8 text (invalid bytes
      #   replaced), for converters
      def text_content = data && data.dup.force_encoding(Encoding::UTF_8).scrub

      # Lowers to a content block.
      #
      # @return [Block::Image, Block::Audio, Block::Document]
      def to_block
        source = block_source
        case type
        when :image then Block::Image.new(source: source)
        when :audio then Block::Audio.new(source: source, mime_type: mime_type)
        else Block::Document.new(source: source, mime_type: mime_type, filename: filename)
        end
      end

      # The attachment a block holds, for converters and fetching.
      #
      # @param block [Block::Image, Block::Audio, Block::Document]
      # @return [Attachment]
      def self.from_block(block)
        src = block.source
        mime = block.respond_to?(:media_type) ? block.media_type : src.media_type
        name = block.respond_to?(:filename) ? block.filename : nil
        case src.kind
        when :base64 then new(data: src.data.to_s.unpack1('m'), mime_type: mime, filename: name)
        when :url then new(url: src.url, mime_type: mime, filename: name)
        else new(file_id: src.file_id, mime_type: mime, filename: name)
        end
      end

      # Lowers +source+ to a content block; see {Attachment}.
      #
      # @param source [String, Pathname, URI, IO, Hash, Attachment, Object]
      # @param mime_type [String, nil] the type, instead of detecting it
      # @param filename [String, nil]
      # @param fetcher [#call, nil] fetches a URL whose type cannot be told
      #   from its name ({Fetcher}); without one, such a URL raises
      # @return [Block::Image, Block::Audio, Block::Document] (a block given
      #   is returned as it is)
      # @raise [AttachmentError] for a missing file or a type that cannot be told
      def self.from(source, mime_type: nil, filename: nil, fetcher: nil)
        return source if Block.block?(source)

        load(source, mime_type: mime_type, filename: filename, fetcher: fetcher).to_block
      end

      # Like {.from}, but returns the {Attachment} rather than its block.
      #
      # @return [Attachment]
      def self.load(source, mime_type: nil, filename: nil, fetcher: nil)
        Attachment::Loader.new(mime_type: mime_type, filename: filename, fetcher: fetcher).load(source)
      end

      # The blocks for a +with:+ list: nil, one source, or an Array of them.
      #
      # @param sources [Object, Array, nil]
      # @param fetcher [#call, nil]
      # @return [Array<Block::Image, Block::Audio, Block::Document>]
      def self.blocks(sources, fetcher: nil)
        list = sources.is_a?(Array) ? sources : [sources].compact
        list.map { |s| from(s, fetcher: fetcher) }
      end

      # @return [Hash] string keys, bytes base64 encoded; nil fields left out
      def to_h
        { 'mime_type' => mime_type, 'filename' => filename, 'data' => data && [data].pack('m0'),
          'url' => url, 'file_id' => file_id }.compact
      end

      # @param hash [Hash] the {#to_h} shape, string or symbol keys
      # @return [Attachment]
      def self.from_h(hash)
        get = ->(k) { Block.fetch(hash, k) }
        new(mime_type: get[:mime_type], filename: get[:filename], data: get[:data]&.unpack1('m'),
            url: get[:url], file_id: get[:file_id])
      end

      # @return [String] without the bytes
      def inspect
        bytes = data && "[#{data.bytesize} bytes]"
        "#<data #{self.class.name} mime_type=#{mime_type.inspect}, filename=#{filename.inspect}, " \
          "data=#{bytes || 'nil'}, url=#{url.inspect}, file_id=#{file_id.inspect}>"
      end
      alias_method :to_s, :inspect

      private

      def block_source
        if data then Block::Source.base64(mime_type, [data].pack('m0'))
        elsif url then Block::Source.new(kind: :url, url: url, media_type: mime_type)
        else Block::Source.new(kind: :file_id, file_id: file_id, media_type: mime_type)
        end
      end
    end
  end
end

require 'cosmos/llm/attachment/mime_type'
require 'cosmos/llm/attachment/loader'
require 'cosmos/llm/attachment/converters'
require 'cosmos/llm/attachment/fetcher'
require 'cosmos/llm/attachment/preparer'
