# frozen_string_literal: true

module Cosmos
  module Llm
    class Attachment
      # MIME type detection without a dependency: magic bytes first, then
      # the file extension, then a text check. ++json+ / +xml+ and similar
      # structured-syntax suffixes count as text, as do a few +application/+
      # types (JSON, YAML, XML, ...).
      #
      # @example
      #   Cosmos::Llm::Attachment::MimeType.detect(File.binread('shot.png')) # => "image/png"
      #   Cosmos::Llm::Attachment::MimeType.from_extension('notes.md')        # => "text/markdown"
      module MimeType
        # The fallback for bytes nothing recognizes.
        BINARY = 'application/octet-stream'

        # Types by file extension.
        EXTENSIONS = {
          'png' => 'image/png', 'jpg' => 'image/jpeg', 'jpeg' => 'image/jpeg', 'gif' => 'image/gif',
          'webp' => 'image/webp', 'heic' => 'image/heic', 'heif' => 'image/heif', 'bmp' => 'image/bmp',
          'tif' => 'image/tiff', 'tiff' => 'image/tiff', 'svg' => 'image/svg+xml', 'ico' => 'image/x-icon',
          'pdf' => 'application/pdf',
          'mp3' => 'audio/mpeg', 'wav' => 'audio/wav', 'ogg' => 'audio/ogg', 'oga' => 'audio/ogg',
          'opus' => 'audio/opus', 'flac' => 'audio/flac', 'aac' => 'audio/aac', 'm4a' => 'audio/mp4',
          'aif' => 'audio/aiff', 'aiff' => 'audio/aiff', 'weba' => 'audio/webm',
          'mp4' => 'video/mp4', 'm4v' => 'video/mp4', 'mov' => 'video/quicktime', 'webm' => 'video/webm',
          'mpeg' => 'video/mpeg', 'mpg' => 'video/mpeg', 'avi' => 'video/x-msvideo', 'wmv' => 'video/x-ms-wmv',
          'flv' => 'video/x-flv', '3gp' => 'video/3gpp',
          'txt' => 'text/plain', 'text' => 'text/plain', 'log' => 'text/plain', 'md' => 'text/markdown',
          'markdown' => 'text/markdown', 'csv' => 'text/csv', 'tsv' => 'text/tab-separated-values',
          'html' => 'text/html', 'htm' => 'text/html', 'css' => 'text/css', 'xml' => 'application/xml',
          'json' => 'application/json', 'jsonl' => 'application/jsonl', 'yaml' => 'application/yaml',
          'yml' => 'application/yaml', 'toml' => 'application/toml', 'rb' => 'text/x-ruby',
          'py' => 'text/x-python', 'js' => 'text/javascript', 'ts' => 'text/x-typescript', 'rs' => 'text/x-rust',
          'go' => 'text/x-go', 'java' => 'text/x-java', 'c' => 'text/x-c', 'h' => 'text/x-c',
          'sh' => 'application/x-sh', 'sql' => 'application/sql', 'rtf' => 'application/rtf',
          'doc' => 'application/msword',
          'docx' => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
          'xls' => 'application/vnd.ms-excel',
          'xlsx' => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
          'ppt' => 'application/vnd.ms-powerpoint',
          'pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
          'odt' => 'application/vnd.oasis.opendocument.text',
          'ods' => 'application/vnd.oasis.opendocument.spreadsheet',
          'odp' => 'application/vnd.oasis.opendocument.presentation',
          'epub' => 'application/epub+zip', 'zip' => 'application/zip'
        }.freeze

        # Spellings normalized to one name.
        ALIASES = {
          'image/jpg' => 'image/jpeg', 'image/pjpeg' => 'image/jpeg', 'audio/mp3' => 'audio/mpeg',
          'audio/mpeg3' => 'audio/mpeg', 'audio/x-mp3' => 'audio/mpeg', 'audio/x-mpeg' => 'audio/mpeg',
          'audio/x-wav' => 'audio/wav', 'audio/wave' => 'audio/wav', 'audio/vnd.wave' => 'audio/wav',
          'audio/x-flac' => 'audio/flac', 'audio/x-aiff' => 'audio/aiff', 'audio/x-m4a' => 'audio/mp4',
          'application/x-pdf' => 'application/pdf', 'text/x-markdown' => 'text/markdown',
          'application/x-yaml' => 'application/yaml', 'text/yaml' => 'application/yaml',
          'text/json' => 'application/json'
        }.freeze

        # +application/+ types that are text.
        TEXT_TYPES = %w[
          application/json application/jsonl application/x-ndjson application/xml application/yaml
          application/toml application/javascript application/ecmascript application/sql application/x-sh
          application/graphql application/x-tex application/x-latex
        ].freeze

        # Structured-syntax suffixes that make a type text.
        TEXT_SUFFIXES = %w[+json +xml +yaml +csv +plain +html].freeze

        # Office and similar formats: documents, not text.
        DOCUMENT_PREFIXES = %w[
          application/vnd.openxmlformats-officedocument. application/vnd.oasis.opendocument.
          application/vnd.ms- application/vnd.apple.
        ].freeze

        # Office and similar formats named without a prefix.
        DOCUMENT_TYPES = %w[application/msword application/rtf application/epub+zip].freeze

        module_function

        # The type of +bytes+, using +filename+'s extension when the bytes
        # do not say.
        #
        # @param bytes [String, nil]
        # @param filename [String, nil]
        # @return [String] {BINARY} when nothing matches
        def detect(bytes, filename: nil)
          sniffed = bytes && sniff(bytes)
          ext = filename && from_extension(filename)
          # A ZIP container (Office, EPUB) and XML or JSON are told apart
          # by the extension.
          return ext if ext && (sniffed.nil? || sniffed == 'application/zip' || text?(sniffed))

          sniffed || ext || (bytes && text_bytes?(bytes) ? 'text/plain' : BINARY)
        end

        # @param name [String] a file name, path or URL
        # @return [String, nil]
        def from_extension(name)
          path = name.to_s.sub(/[?#].*\z/m, '')
          EXTENSIONS[File.extname(path).delete_prefix('.').downcase]
        end

        # @param type [String, nil] e.g. +"Image/JPG; charset=x"+
        # @return [String, nil] lowercase, parameters dropped, aliases resolved
        def normalize(type)
          return nil if type.nil?

          base = type.to_s.split(';').first.to_s.strip.downcase
          return nil if base.empty?

          ALIASES.fetch(base, base)
        end

        # The type the leading bytes show, or nil.
        #
        # @param bytes [String]
        # @return [String, nil]
        def sniff(bytes) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
          head = bytes.byteslice(0, 64).to_s.b
          return 'image/png' if head.start_with?("\x89PNG\r\n\x1A\n".b)
          return 'image/jpeg' if head.start_with?("\xFF\xD8\xFF".b)
          return 'image/gif' if head.start_with?('GIF87a', 'GIF89a')
          return 'application/pdf' if head.start_with?('%PDF-')
          return riff(head) if head.start_with?('RIFF')
          return 'audio/mpeg' if head.start_with?('ID3') || mp3_frame?(head)
          return 'audio/ogg' if head.start_with?('OggS')
          return 'audio/flac' if head.start_with?('fLaC')
          return 'video/webm' if head.start_with?("\x1A\x45\xDF\xA3".b)
          return 'image/bmp' if head.start_with?('BM') && head.bytesize > 14 && head.byteslice(6, 4) == "\0\0\0\0".b
          return 'image/tiff' if head.start_with?("II*\0".b, "MM\0*".b)
          return 'application/zip' if head.start_with?("PK\x03\x04".b)
          return iso_media(head) if head.byteslice(4, 4) == 'ftyp'

          text_head(bytes)
        end

        # RIFF containers by their form type.
        RIFF = { 'WAVE' => 'audio/wav', 'WEBP' => 'image/webp', 'AVI ' => 'video/x-msvideo' }.freeze

        # @api private
        def riff(head) = RIFF[head.byteslice(8, 4)]

        # @api private
        def mp3_frame?(head)
          head.bytesize >= 2 && head.getbyte(0) == 0xFF && (head.getbyte(1) & 0xE0) == 0xE0 &&
            (head.getbyte(1) & 0x06) != 0
        end

        # @api private
        def iso_media(head)
          case head.byteslice(8, 4)
          when 'heic', 'heix' then 'image/heic'
          when 'mif1', 'msf1' then 'image/heif'
          when 'avif' then 'image/avif'
          when 'M4A ', 'M4B ' then 'audio/mp4'
          when 'qt  ' then 'video/quicktime'
          when /\A3g/ then 'video/3gpp'
          else 'video/mp4'
          end
        end

        # SVG, HTML and XML that announce themselves.
        #
        # @api private
        def text_head(bytes)
          head = bytes.byteslice(0, 512).to_s.dup.force_encoding(Encoding::UTF_8)
          return nil unless head.valid_encoding? || text_bytes?(bytes)

          start = head.scrub('').lstrip.delete_prefix("\uFEFF")
          return 'image/svg+xml' if start.start_with?('<svg') || (start.start_with?('<?xml') && start.include?('<svg'))
          return 'text/html' if start.match?(/\A<(!doctype html|html)/i)
          return 'application/xml' if start.start_with?('<?xml')

          nil
        end

        # Whether +bytes+ read as UTF-8 text with no NUL bytes.
        #
        # @param bytes [String]
        # @return [Boolean]
        def text_bytes?(bytes)
          sample = bytes.byteslice(0, 8192).to_s
          return true if sample.empty?
          return false if sample.b.include?("\0")

          # A sample cut mid-character is still text.
          utf8 = sample.dup.force_encoding(Encoding::UTF_8)
          utf8.valid_encoding? || utf8.byteslice(0, utf8.bytesize - 3).to_s.valid_encoding?
        end

        # @return [Boolean]
        def image?(type) = type.to_s.start_with?('image/') && !svg?(type)

        # @return [Boolean]
        def audio?(type) = type.to_s.start_with?('audio/')

        # @return [Boolean]
        def video?(type) = type.to_s.start_with?('video/')

        # @return [Boolean]
        def pdf?(type) = type.to_s == 'application/pdf'

        # @return [Boolean] SVG, which is an image that is also XML text
        def svg?(type) = type.to_s == 'image/svg+xml'

        # @return [Boolean] text, including JSON, XML, YAML and +*+json+-style types
        def text?(type)
          t = type.to_s
          t.start_with?('text/') || TEXT_TYPES.include?(t) || TEXT_SUFFIXES.any? { |s| t.end_with?(s) }
        end

        # @return [Boolean] an Office-style document (not PDF, not text)
        def document?(type)
          t = type.to_s
          return false if pdf?(t) || text?(t)

          DOCUMENT_TYPES.include?(t) || DOCUMENT_PREFIXES.any? { |p| t.start_with?(p) }
        end

        # The model input modality a type needs, as the model registry
        # names them ({ModelInfo#input_modalities}), or nil for one the
        # registry does not describe (text, Office documents).
        #
        # @param type [String, nil]
        # @return [String, nil] +"image"+, +"pdf"+, +"audio"+ or +"video"+
        def modality(type)
          if image?(type) then 'image'
          elsif pdf?(type) then 'pdf'
          elsif audio?(type) then 'audio'
          elsif video?(type) then 'video'
          end
        end
      end
    end
  end
end
