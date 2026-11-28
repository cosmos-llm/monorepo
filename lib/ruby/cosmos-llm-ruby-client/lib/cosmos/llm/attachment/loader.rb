# frozen_string_literal: true

require 'pathname'
require 'uri'

module Cosmos
  module Llm
    class Attachment
      # Reads a source into an {Attachment}; see {Attachment.from} for the
      # sources it takes.
      #
      # @api private
      class Loader
        URL = %r{\Ahttps?://}i
        DATA_URL = /\Adata:([^;,]*)((?:;[^;,]*)*),(.*)\z/m

        # @param mime_type [String, nil]
        # @param filename [String, nil]
        # @param fetcher [#call, nil]
        def initialize(mime_type: nil, filename: nil, fetcher: nil)
          @mime_type = MimeType.normalize(mime_type)
          @filename = filename
          @fetcher = fetcher
        end

        # @param source [Object]
        # @return [Attachment]
        def load(source)
          case source
          when Attachment then source
          when Hash then from_hash(source)
          when Pathname then from_path(source.to_s)
          when URI::HTTP then from_url(source.to_s)
          when String then from_string(source)
          else
            raise ArgumentError, "cannot attach #{source.class}" unless source.respond_to?(:read)

            from_io(source)
          end
        end

        private

        def from_string(str)
          return from_url(str) if str.match?(URL)
          return from_data_url(str) if str.start_with?('data:')
          return bytes(str, nil) if str.encoding == Encoding::BINARY

          from_path(str)
        end

        def from_hash(hash)
          get = ->(k) { Block.fetch(hash, k) }
          sub = Loader.new(mime_type: get[:mime_type] || @mime_type, filename: get[:filename] || @filename,
                           fetcher: @fetcher)
          if (path = get[:path]) then sub.send(:from_path, path.to_s)
          elsif (url = get[:url]) then sub.send(:from_url, url.to_s)
          elsif (data = get[:data]) then sub.send(:bytes, data.to_s, nil)
          elsif (id = get[:file_id]) then sub.send(:from_file_id, id.to_s)
          else raise ArgumentError, 'an attachment hash needs path:, url:, data: or file_id:'
          end
        end

        def from_path(path)
          raise AttachmentError, "no such file to attach: #{path}" unless File.file?(path)

          bytes(File.binread(path), File.basename(path))
        rescue SystemCallError => e
          raise AttachmentError, "cannot read #{path}: #{e.message}"
        end

        def from_io(io)
          io.rewind if io.respond_to?(:rewind)
          name = io.respond_to?(:path) && io.path ? File.basename(io.path.to_s) : nil
          name ||= io.original_filename if io.respond_to?(:original_filename)
          bytes(io.read.to_s, name)
        end

        def from_data_url(str)
          match = DATA_URL.match(str) or raise AttachmentError, 'malformed data: URL'
          params = match[2].split(';')
          payload = params.include?('base64') ? match[3].unpack1('m') : URI.decode_www_form_component(match[3])
          type = @mime_type || (MimeType.normalize(match[1]) unless match[1].empty?)
          Loader.new(mime_type: type, filename: @filename).send(:bytes, payload, nil)
        end

        def from_url(url)
          name = @filename || url_filename(url)
          type = @mime_type || MimeType.from_extension(url)
          return Attachment.new(url: url, mime_type: type, filename: name) if type

          fetch(url, name)
        end

        def from_file_id(id)
          Attachment.new(file_id: id, mime_type: @mime_type, filename: @filename)
        end

        # A URL whose type its name does not tell is fetched, so the type
        # can be read from the reply and the bytes.
        def fetch(url, name)
          unless @fetcher
            raise AttachmentError, "cannot tell the type of #{url} from its name; pass mime_type:, " \
                                   'or attach it through a Chat, whose client can fetch it'
          end

          fetched = @fetcher.call(url)
          Loader.new(mime_type: fetched.mime_type == MimeType::BINARY ? nil : fetched.mime_type,
                     filename: name || fetched.filename).send(:bytes, fetched.data, nil)
        end

        def bytes(data, name)
          name = @filename || name
          type = @mime_type || MimeType.detect(data, filename: name)
          if type == MimeType::BINARY
            raise AttachmentError, "cannot tell the type of #{name || 'these bytes'}; pass mime_type:"
          end

          Attachment.new(data: data, mime_type: type, filename: name || default_name(type))
        end

        def url_filename(url)
          base = File.basename(URI.parse(url).path.to_s)
          base.empty? || base == '/' ? nil : URI.decode_www_form_component(base)
        rescue URI::InvalidURIError
          nil
        end

        def default_name(type)
          ext = MimeType::EXTENSIONS.key(type)
          "attachment#{".#{ext}" if ext}"
        end
      end
    end
  end
end
