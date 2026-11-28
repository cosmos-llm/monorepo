# frozen_string_literal: true

require_relative 'base'
require_relative '../tagged'

module Cosmos
  module Llm
    module Predict
      module Adapters
        # Lays each field out inside its own +<name>…</name>+ tag.
        #
        #   <summary>
        #   The document argues that ...
        #   </summary>
        #
        #   <confidence>
        #   0.82
        #   </confidence>
        #
        # An alternative to JSON for long free-text fields, which models escape
        # badly inside JSON strings. A value holding its own close tag goes in a
        # +<![CDATA[…]]>+ section, which {.render_field} adds when needed.
        # Replies are read with {Tagged::StreamParser}, so text around the tags
        # is ignored, and the last copy of a repeated field wins. The Ruby half
        # of the Rust +TaggedAdapter+.
        #
        # @example
        #   adapter = TaggedAdapter.new
        #   reply = "<code><![CDATA[if a < b { \"</code>\" }]]></code>\n<lines>1</lines>"
        #   adapter.parse(Cosmos::Llm::Signature.parse('question -> code, lines: int'), reply)
        #   # => { code: "if a < b { \"</code>\" }", lines: 1 }
        class TaggedAdapter < Base
          # @return [Integer, nil] the cap on each output field, tags included
          attr_reader :max_field_bytes

          # @param max_field_bytes [Integer, nil] caps each output field at this
          #   many UTF-8 bytes, tags included; nil leaves fields uncapped
          def initialize(max_field_bytes: nil)
            super()
            @max_field_bytes = max_field_bytes
          end

          # Renders one field as a tag, using CDATA when the value would
          # otherwise end its own tag early.
          #
          # @param name [String, Symbol]
          # @param text [String]
          # @return [String]
          # @example
          #   TaggedAdapter.render_field('a', 'x < y')     # => "<a>\nx < y\n</a>"
          #   TaggedAdapter.render_field('a', '</a> ]]>')  # => "<a><![CDATA[</a> ]]]]><![CDATA[>]]></a>"
          def self.render_field(name, text)
            if text.include?("</#{name}") || text.include?('<![CDATA[')
              escaped = text.gsub(']]>', ']]]]><![CDATA[>')
              "<#{name}><![CDATA[#{escaped}]]></#{name}>"
            else
              "<#{name}>\n#{text}\n</#{name}>"
            end
          end

          # The grammar replies to +signature+ are parsed with: one top-level
          # text tag per output field.
          #
          # @param signature [Class]
          # @return [Tagged::Grammar]
          def grammar(signature)
            names = signature.output_fields.keys.map(&:to_s)
            tags = names.map { |name| Tagged::TagSpec.text(name, max_bytes: @max_field_bytes) }
            Tagged::Grammar.new(top: names, tags: tags)
          end

          # (see Base#format_instructions)
          def format_instructions(signature)
            lines = ['Respond with each output field inside its own tag, in this exact structure:', '']
            signature.output_fields.each_value do |field|
              lines.push("<#{field.name}>", "{#{field.name}, #{field.type_hint}}", "</#{field.name}>", '')
            end
            lines << 'Write values as plain text, without escaping. If a value contains its own closing tag, ' \
                     'wrap the value in <![CDATA[ ... ]]>.'
            lines.join("\n")
          end

          # (see Base#render_inputs)
          def render_inputs(signature, inputs)
            render_fields(signature.input_fields.keys.filter_map { |name| [name, inputs[name]] if inputs.key?(name) })
          end

          # (see Base#render_demo_outputs)
          def render_demo_outputs(signature, demo)
            render_fields(demo_outputs(signature, demo).to_a)
          end

          # Reads each output field's tag out of a completion.
          #
          # @param signature [Class] the signature being satisfied
          # @param completion [String] the raw model output
          # @return [Hash{Symbol => String}] raw text keyed by field name
          # @raise [ParseError] when the reply breaks the tag structure, a field
          #   is over its cap, or no field tag appears at all
          def extract(signature, completion)
            events = begin
              Tagged::StreamParser.parse(grammar(signature), completion)
            rescue Tagged::ParseError => e
              raise ParseError.new(e.message, completion: completion, signature: signature)
            end
            out = {}
            events.each do |event|
              out[event.tag.to_sym] = event.text.strip if event.is_a?(Tagged::Close) && event.text
            end
            return out unless out.empty?

            first = signature.output_fields.keys.first || 'field'
            raise ParseError.new("Expected field tags like <#{first}>...</#{first}> but found none in the response.",
                                 completion: completion, signature: signature)
          end

          private

          def render_fields(pairs)
            pairs.map { |name, value| self.class.render_field(name, render_value(value)) }.join("\n\n")
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
