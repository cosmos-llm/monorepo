# frozen_string_literal: true

module Cosmos
  module Llm
    class Attachment
      # Turns attachments a provider cannot take into text.
      #
      # Converters are keyed by MIME type: an exact type
      # (+"text/csv"+), a family (+"image/*"+) or +"*"+. For an attachment,
      # the converters for its exact type run first, then its family's,
      # then +"*"+'s, in list order. Each is called with the {Attachment}
      # (bytes in hand) and returns a String, a {Block::Text}, or nil to
      # pass to the next. The first text wins; when none gives any, the
      # attachment raises {UnsupportedAttachmentError}.
      #
      # Converters run only when the attachment cannot go as it is: the
      # protocol has no way to carry it, or the model registry says the
      # model does not take that input. The history keeps the original, so
      # a later switch to a model that takes it sends it as it is.
      #
      # Shipped: {TEXT} under +"*"+, which reads every text type (plain,
      # Markdown, CSV, JSON, YAML, XML, source code, SVG) and wraps it in a
      # +<file>+ tag. No provider takes those as documents, so they always
      # arrive as text. Office files are not converted; add a converter
      # for them.
      #
      # @example Replace an image the model cannot see with OCR text
      #   Cosmos::Llm.configure do |config|
      #     config.attachment_converters['image/*'] = [->(att) { Ocr.read(att.data) }]
      #   end
      module Converters
        # The tag {TEXT} wraps a file in.
        TAG = 'file'

        # Wraps +text+ in a +<file name=... mime_type=...>+ tag. A closing
        # tag inside the text is escaped, so the file cannot end its own
        # wrapper early.
        #
        # @param attachment [Attachment]
        # @param text [String]
        # @return [String]
        def self.wrap(attachment, text)
          attrs = { 'name' => attachment.filename, 'mime_type' => attachment.mime_type }.compact
          open = attrs.map { |k, v| " #{k}=\"#{escape(v)}\"" }.join
          "<#{TAG}#{open}>\n#{text.chomp.gsub(%r{</(#{TAG})}i, '<\/\1')}\n</#{TAG}>"
        end

        # @api private
        def self.escape(value)
          value.to_s.gsub(/[&<>"]/, '&' => '&amp;', '<' => '&lt;', '>' => '&gt;', '"' => '&quot;')
        end

        # Reads any text attachment (see {MimeType.text?}, SVG included) as
        # UTF-8 and wraps it ({.wrap}); nil for other types.
        TEXT = lambda do |attachment|
          next nil unless MimeType.text?(attachment.mime_type)

          Converters.wrap(attachment, attachment.text_content.to_s)
        end

        # @return [Hash{String => Array<#call>}] the shipped converters
        def self.defaults = { '*' => [TEXT] }

        # The converters for +mime_type+, most specific first.
        #
        # @param table [Hash{String => Array<#call>}]
        # @param mime_type [String, nil]
        # @return [Array<#call>]
        def self.for(table, mime_type)
          type = mime_type.to_s
          keys = [type, "#{type.split('/').first}/*", '*'].uniq
          keys.flat_map { |k| Array(table[k]) }
        end

        # Runs the chain for +attachment+.
        #
        # @param table [Hash{String => Array<#call>}]
        # @param attachment [Attachment]
        # @return [Block::Text, nil] nil when every converter passed
        def self.convert(table, attachment)
          self.for(table, attachment.mime_type).each do |converter|
            out = converter.call(attachment)
            return out if out.is_a?(Block::Text)
            return Block::Text.new(text: out) if out.is_a?(String)
          end
          nil
        end
      end
    end
  end
end
