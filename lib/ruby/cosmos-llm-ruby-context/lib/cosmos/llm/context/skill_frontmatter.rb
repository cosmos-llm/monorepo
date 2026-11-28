# frozen_string_literal: true

module Cosmos
  module Llm
    module Context
      # The small frontmatter reader of the Rust definition files
      # (+cosmos-llm-agent-core/src/defs.rs+), ported so a +SKILL.md+ reads
      # the same in both languages. It is not YAML.
      #
      # The frontmatter is the block between a leading +---+ line and the
      # next +---+ line. Values are bare or quoted strings, +[a, b]+ lists,
      # +-+ block lists, booleans and integers. Keys have +-+ turned into
      # +_+, so +allowed-tools+ is +allowed_tools+.
      #
      # @api private
      module SkillFrontmatter
        module_function

        # @param text [String]
        # @return [Array(Hash{String => Object}, String)] the keys and the body;
        #   without frontmatter, an empty hash and the whole text
        def parse(text)
          text = text.delete_prefix([0xFEFF].pack('U'))
          lines = text.lines(chomp: true)
          return [{}, text] unless lines.first&.rstrip == '---'

          close = lines.drop(1).index { |l| l.rstrip == '---' }
          return [{}, text] unless close

          map = read_keys(lines[1, close])
          body = lines.drop(close + 2).join("\n")
          body << "\n" if text.end_with?("\n")
          [map, body.sub(/\A\n+/, '')]
        end

        # Makes a list-valued key accept +"a, b"+ as well as +[a, b]+.
        #
        # @param map [Hash]
        # @param key [String]
        def listify!(map, key)
          value = map[key]
          map[key] = value.split(/[, ]/).map(&:strip).reject(&:empty?) if value.is_a?(String)
        end

        def read_keys(front)
          map = {}
          i = 0
          while i < front.length
            line = front[i]
            i += 1
            next if line.strip.empty? || line.strip.start_with?('#')

            key, sep, value = line.partition(':')
            next if sep.empty?

            key = key.strip.tr('-', '_')
            value = value.strip
            if value.empty?
              items = []
              while i < front.length && (item = front[i].strip.delete_prefix!('- '))
                items << scalar(item)
                i += 1
              end
              map[key] = items.empty? ? '' : items
            elsif value.start_with?('[') && value.end_with?(']')
              map[key] = value[1...-1].split(',').map(&:strip).reject(&:empty?).map { |s| scalar(s) }
            else
              map[key] = scalar(value)
            end
          end
          map
        end

        def scalar(text)
          s = text.strip
          return s[1...-1] if s.length >= 2 && ((s.start_with?('"') && s.end_with?('"')) ||
                                                (s.start_with?("'") && s.end_with?("'")))
          return true if s == 'true'
          return false if s == 'false'
          return Integer(s, 10) if s.match?(/\A[+-]?\d+\z/)

          s
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
