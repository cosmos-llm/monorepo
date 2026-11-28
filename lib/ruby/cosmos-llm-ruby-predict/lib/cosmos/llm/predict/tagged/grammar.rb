# frozen_string_literal: true

require 'json'

require_relative 'errors'

module Cosmos
  module Llm
    module Predict
      # The streaming tagged-reply parser; see +predict/tagged.rb+.
      module Tagged
        # The cap on a single tag token (+<NAME attr="…">+), in UTF-8 bytes,
        # when a grammar does not set one.
        DEFAULT_MAX_TAG_BYTES = 4096

        # How a tag's content is read:
        #
        # - +children+: only child tags and whitespace; other text earns an
        #   +unexpected_text+ warning and is dropped.
        # - +text+: a leaf; everything up to the matching close tag is text,
        #   delivered in the {Close} event. A +<+ that does not start the close
        #   tag is literal, and +<![CDATA[…]]>+ sections are unwrapped.
        # - +raw+: read like +text+, but delivered once in a separate {Body}
        #   event, so a large payload can be routed away from the event stream.
        BODY_KINDS = %w[children text raw].freeze

        # Whether +name+ is a tag name the parser can read: an ASCII letter or
        # +_+, then letters, digits, +_+, +-+, +.+ or +:+.
        #
        # @param name [String]
        # @return [Boolean]
        def self.tag_name?(name)
          name.is_a?(String) && name.match?(/\A[A-Za-z_][A-Za-z0-9_\-.:]*\z/)
        end

        # Names an attribute of the nearest enclosing tag called +tag+ (or of
        # the tag itself). The Rust +AttrRef+.
        AttrRef = Data.define(:tag, :attr) do
          def initialize(tag:, attr:)
            super(tag: tag.to_s, attr: attr.to_s)
          end

          # @param hash [Hash] the serde shape
          # @return [AttrRef]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(tag: h.fetch('tag'), attr: h.fetch('attr'))
          end

          # @return [Hash] the serde shape
          def to_h
            { 'tag' => tag, 'attr' => attr }
          end
        end

        # The type of an attribute value, which decides the JSON value in
        # events. The Rust +AttrType+, tagged by +kind+:
        #
        # - +string+: kept as written;
        # - +boolean+: +true+/+false+ (or +1+/+0+);
        # - +integer+ (+min+, +max+): a whole number, clamped into range with a
        #   +value_clamped+ warning;
        # - +number+ (+min+, +max+, +max_attr+): a finite number, clamped the
        #   same way; +max_attr+ takes the maximum from an enclosing tag's
        #   attribute, such as the +scale+ a run declared, falling back to +max+;
        # - +enum+ (+values+): one of a fixed set; another value is kept, with
        #   an +unknown_value+ warning.
        AttrType = Data.define(:kind, :min, :max, :max_attr, :values) do
          def initialize(kind:, min: nil, max: nil, max_attr: nil, values: [])
            kind = kind.to_s
            number = kind == 'number'
            min = number ? min&.to_f : min&.then { Integer(_1) }
            max = number ? max&.to_f : max&.then { Integer(_1) }
            max_attr = AttrRef.from_h(max_attr) if max_attr.is_a?(Hash)
            super(kind: kind, min: min, max: max, max_attr: max_attr, values: Array(values).map(&:to_s).freeze)
          end

          # @return [AttrType] a string kept as written
          def self.string
            new(kind: 'string')
          end

          # @return [AttrType] a boolean
          def self.boolean
            new(kind: 'boolean')
          end

          # @param min [Integer, nil]
          # @param max [Integer, nil]
          # @return [AttrType] an integer in +min..max+
          def self.integer(min = nil, max = nil)
            new(kind: 'integer', min: min, max: max)
          end

          # @param min [Numeric, nil]
          # @param max [Numeric, nil]
          # @return [AttrType] a number in +min..max+
          def self.number(min = nil, max = nil)
            new(kind: 'number', min: min, max: max)
          end

          # @param min [Numeric, nil]
          # @param max_attr [AttrRef] the enclosing attribute holding the maximum
          # @return [AttrType] a number from +min+ up to an enclosing tag's attribute
          def self.scaled(min, max_attr)
            new(kind: 'number', min: min, max_attr: max_attr)
          end

          # @param values [Array<String>]
          # @return [AttrType] one of +values+
          def self.one_of(values)
            new(kind: 'enum', values: values)
          end

          # @param hash [Hash] the serde shape
          # @return [AttrType]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(kind: h.fetch('kind'), min: h['min'], max: h['max'], max_attr: h['max_attr'],
                values: h['values'] || [])
          end

          # @return [String] the name used in an +invalid_attr+ warning
          def type_name
            %w[boolean integer number].include?(kind) ? kind : 'value'
          end

          # @return [Hash] the serde shape
          def to_h
            case kind
            when 'integer', 'number'
              { 'kind' => kind, 'min' => min, 'max' => max, 'max_attr' => max_attr&.to_h }.compact
            when 'enum' then { 'kind' => kind, 'values' => values.dup }
            else { 'kind' => kind }
            end
          end
        end

        # A declared attribute: its name, its {AttrType}, and whether a
        # missing value earns a +missing_attr+ warning. The Rust +AttrSpec+.
        AttrSpec = Data.define(:name, :type, :required) do
          def initialize(name:, type:, required: false)
            type = AttrType.from_h(type) if type.is_a?(Hash)
            super(name: name.to_s, type: type, required: required ? true : false)
          end

          # @param hash [Hash] the serde shape
          # @return [AttrSpec]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(name: h.fetch('name'), type: h.fetch('type'), required: h['required'] || false)
          end

          # @return [Hash] the serde shape
          def to_h
            hash = { 'name' => name, 'type' => type.to_h }
            hash['required'] = true if required
            hash
          end
        end

        # One tag of a {Grammar}. The Rust +TagSpec+:
        #
        # - +name+, matched case-sensitively, and +body+ (one of {BODY_KINDS});
        # - +attrs+: declared attributes; undeclared ones are kept as strings;
        # - +children+: tags allowed directly inside a +children+ tag, and
        #   +required_children+, which must appear before it closes;
        # - +requires+: tags that must have closed earlier in the reply before
        #   this one may open;
        # - +max_count+: copies allowed per parent; later ones are skipped with a
        #   +duplicate_tag+ warning;
        # - +max_bytes+: the UTF-8 byte cap on the whole block, opening tag
        #   through closing tag, falling back to {Grammar#max_block_bytes};
        # - +non_empty+: for text and raw bodies, whether an all-whitespace
        #   body is an error.
        TagSpec = Data.define(:name, :body, :attrs, :children, :required_children, :requires, :max_count,
                              :max_bytes, :non_empty) do
          def initialize(name:, body:, attrs: [], children: [], required_children: [], requires: [], max_count: nil,
                         max_bytes: nil, non_empty: false)
            super(name: name.to_s, body: body.to_s,
                  attrs: attrs.map { |a| a.is_a?(AttrSpec) ? a : AttrSpec.from_h(a) }.freeze,
                  children: children.map(&:to_s).freeze, required_children: required_children.map(&:to_s).freeze,
                  requires: requires.map(&:to_s).freeze, max_count: max_count&.then { Integer(_1) },
                  max_bytes: max_bytes&.then { Integer(_1) }, non_empty: non_empty ? true : false)
          end

          # @param name [String]
          # @param children [Array<String>]
          # @return [TagSpec] a +children+ tag allowing +children+
          def self.children(name, children, **options)
            new(name: name, body: 'children', children: children, **options)
          end

          # @param name [String]
          # @return [TagSpec] a +text+ tag
          def self.text(name, **options)
            new(name: name, body: 'text', **options)
          end

          # @param name [String]
          # @return [TagSpec] a +raw+ tag
          def self.raw(name, **options)
            new(name: name, body: 'raw', **options)
          end

          # @param hash [Hash] the serde shape
          # @return [TagSpec]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_sym)
            new(**h.slice(*members))
          end

          # @return [Hash] the serde shape; empty fields left out
          def to_h
            hash = { 'name' => name, 'body' => body }
            hash['attrs'] = attrs.map(&:to_h) unless attrs.empty?
            hash['children'] = children.dup unless children.empty?
            hash['required_children'] = required_children.dup unless required_children.empty?
            hash['requires'] = requires.dup unless requires.empty?
            hash['max_count'] = max_count unless max_count.nil?
            hash['max_bytes'] = max_bytes unless max_bytes.nil?
            hash['non_empty'] = true if non_empty
            hash
          end
        end

        # Declares the tags of an XML-ish reply format. The Ruby half of the
        # Rust +TaggedGrammar+, with the same serde shape, so a grammar file
        # reads the same in both.
        #
        # A grammar is plain data: the critique format, a signature's output
        # tags, or any other layout is one instance.
        #
        # - +top+: tags allowed at the top level, outside every other tag. Text
        #   outside them is ignored, so a model may write a preamble.
        # - +required_top+: top-level tags that must appear before the end.
        # - +tags+: every tag the format knows. A tag not listed is skipped
        #   with an +unknown_tag+ warning.
        # - +max_block_bytes+: the cap on any block whose {TagSpec#max_bytes}
        #   is unset, and on skipped unknown blocks; nil leaves them uncapped.
        # - +max_tag_bytes+: the cap on one tag token, from +<+ to +>+.
        #
        # @example
        #   grammar = Grammar.new(top: ['answer'], tags: [TagSpec.text('answer', max_bytes: 1024)])
        #   grammar.validate!
        Grammar = Data.define(:top, :required_top, :tags, :max_block_bytes, :max_tag_bytes) do
          def initialize(top:, tags: [], required_top: [], max_block_bytes: nil,
                         max_tag_bytes: DEFAULT_MAX_TAG_BYTES)
            super(top: top.map(&:to_s).freeze, required_top: required_top.map(&:to_s).freeze,
                  tags: tags.map { |t| t.is_a?(TagSpec) ? t : TagSpec.from_h(t) }.freeze,
                  max_block_bytes: max_block_bytes&.then { Integer(_1) }, max_tag_bytes: Integer(max_tag_bytes))
          end

          # @param hash [Hash] the serde shape
          # @return [Grammar]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_sym)
            new(**h.slice(*members))
          end

          # @param text [String] JSON
          # @return [Grammar]
          def self.from_json(text)
            from_h(JSON.parse(text))
          end

          # @return [Hash] the serde shape
          def to_h
            hash = { 'top' => top.dup }
            hash['required_top'] = required_top.dup unless required_top.empty?
            hash['tags'] = tags.map(&:to_h)
            hash['max_block_bytes'] = max_block_bytes unless max_block_bytes.nil?
            hash['max_tag_bytes'] = max_tag_bytes
            hash
          end

          # @return [String]
          def to_json(*args)
            to_h.to_json(*args)
          end

          # @param name [String]
          # @return [TagSpec, nil] the spec for +name+, if declared
          def tag(name)
            tags.find { |t| t.name == name.to_s }
          end

          # Checks that every name the grammar mentions is declared once and is
          # a valid tag name, with the same messages as Rust's +validate+.
          #
          # @return [self]
          # @raise [GrammarError] naming the first problem
          def validate!
            names = {}
            tags.each do |t|
              raise GrammarError, "'#{t.name}' is not a valid tag name" unless Tagged.tag_name?(t.name)
              raise GrammarError, "tag '#{t.name}' is declared twice" if names[t.name]
              raise GrammarError, "tag '#{t.name}' has body #{t.body.inspect}" unless BODY_KINDS.include?(t.body)

              names[t.name] = true
            end
            (top + required_top).each do |name|
              raise GrammarError, "top-level tag '#{name}' is not declared" unless names[name]
            end
            required_top.each do |name|
              raise GrammarError, "required tag '#{name}' is not allowed at the top" unless top.include?(name)
            end
            raise GrammarError, 'max_tag_bytes must be positive' unless max_tag_bytes.positive?

            tags.each { |t| validate_tag(t, names) }
            self
          end

          private

          def validate_tag(spec, names)
            (spec.children + spec.requires).each do |name|
              raise GrammarError, "tag '#{spec.name}' names undeclared '#{name}'" unless names[name]
            end
            spec.required_children.each do |name|
              next if spec.children.include?(name)

              raise GrammarError, "tag '#{spec.name}' requires child '#{name}' it does not allow"
            end
            if spec.body != 'children' && !spec.children.empty?
              raise GrammarError, "#{spec.body.capitalize} tag '#{spec.name}' cannot have children"
            end

            spec.attrs.each do |attr|
              ref = attr.type.max_attr
              next if ref.nil? || names[ref.tag]

              raise GrammarError, "attribute '#{spec.name}.#{attr.name}' refers to undeclared '#{ref.tag}'"
            end
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
