# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Memory
      # The small subset of YAML front matter that memory files use, read and
      # written exactly as the Rust crate's +frontmatter+ module does.
      #
      # Scalars (+key: value+, plain, +"double"+ or +'single'+ quoted) and one
      # level of nesting (+key:+ followed by indented +sub: value+ lines).
      # Nested keys come back dotted: +metadata.type+. Lists, multi-line
      # scalars and deeper nesting are not memory-file shapes and are skipped.
      #
      # @api private
      module FrontMatter
        # Characters a plain scalar may not start with.
        INDICATORS = ['-', '?', ':', ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', "'", '"', '%',
                      '@', '`'].freeze

        # Words YAML would read as something other than a string.
        RESERVED = %w[true false yes no on off null ~].freeze

        # What Rust's +str::parse::<f64>+ accepts.
        FLOAT = /\A[+-]?(?:inf|infinity|nan|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)\z/i

        module_function

        # Splits +text+ into front-matter fields and the trimmed body. Text
        # that does not open with a +---+ line, or never closes it, is all
        # body.
        #
        # @param text [String]
        # @return [Array(Hash{String => String}, String)] fields sorted by key, and the body
        def parse(text)
          text = text.delete_prefix("\u{feff}")
          lines = text.each_line.to_a
          return [{}, ''] if lines.empty?
          return [{}, Text.trim(text)] unless Text.trim_end(lines.first) == '---'

          consumed = lines.first.bytesize
          header = []
          closed = false
          lines.drop(1).each do |line|
            consumed += line.bytesize
            if Text.trim_end(line) == '---'
              closed = true
              break
            end
            header << line.sub(/[\r\n]+\z/, '')
          end
          return [{}, Text.trim(text)] unless closed

          body = text.byteslice(consumed, text.bytesize - consumed).force_encoding(Encoding::UTF_8)
          [read_header(header).sort.to_h, Text.trim(body)]
        end

        # @api private
        def read_header(header)
          fields = {}
          parent = nil
          header.each do |line|
            trimmed = Text.trim_start(line)
            next if trimmed.empty? || trimmed.start_with?('#')

            indented = trimmed.length != line.length
            key, sep, value = trimmed.partition(':')
            next if sep.empty?

            key = Text.trim(key)
            next if key.empty? || key.start_with?('-')

            value = Text.trim(value)
            if indented
              fields["#{parent}.#{key}"] = unquote(value) if parent && !value.empty?
            elsif value.empty?
              parent = key
            else
              parent = nil
              fields[key] = unquote(value)
            end
          end
          fields
        end

        # @api private
        def unquote(value)
          if value.bytesize >= 2 && value.start_with?('"') && value.end_with?('"')
            begin
              parsed = JSON.parse(value)
              return parsed if parsed.is_a?(String)
            rescue JSON::ParserError
              nil
            end
            return value[1...-1]
          end
          return value[1...-1].gsub("''", "'") if value.bytesize >= 2 && value.start_with?("'") && value.end_with?("'")

          value
        end

        # Renders fields (dotted keys nest one level) and a body. Top-level
        # keys keep their order; nested keys are grouped under their parent,
        # at the position of the parent's first key.
        #
        # @param fields [Array<Array(String, String)>]
        # @param body [String]
        # @return [String]
        def render(fields, body)
          out = +"---\n"
          groups = {}
          order = []
          fields.each do |key, value|
            parent, sub = key.split('.', 2)
            if sub.nil?
              order << [:top, key, value]
            else
              order << [:group, parent] unless groups.key?(parent)
              (groups[parent] ||= []) << [sub, value]
            end
          end
          order.each do |slot|
            if slot[0] == :top
              out << "#{slot[1]}: #{quote(slot[2])}\n"
            else
              out << "#{slot[1]}:\n"
              groups[slot[1]].each { |k, v| out << "  #{k}: #{quote(v)}\n" }
            end
          end
          out << "---\n"
          body = Text.trim(body)
          out << "\n" << body << "\n" unless body.empty?
          out
        end

        # The value as a YAML scalar that reads back as the same string.
        #
        # @param value [String]
        # @return [String]
        def quote(value)
          plain?(value) ? value : JSON.generate(value)
        end

        # @api private
        def plain?(value)
          !value.empty? && Text.trim(value) == value && !value.include?(': ') && !value.include?(' #') &&
            !value.end_with?(':') && !value.match?(/\p{Cc}/) && !value.start_with?(*INDICATORS) &&
            !RESERVED.include?(value.downcase(:ascii)) && !value.match?(FLOAT)
        end
      end
    end
  end
end
