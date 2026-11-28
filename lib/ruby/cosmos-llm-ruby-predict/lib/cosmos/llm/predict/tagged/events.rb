# frozen_string_literal: true

module Cosmos
  module Llm
    module Predict
      # The streaming tagged-reply parser; see +predict/tagged.rb+.
      module Tagged
        # The kinds of {ParserWarning}, as in Rust's +WarningKind+:
        #
        # - +unknown_tag+: a tag the grammar does not declare, inside a known
        #   tag; skipped;
        # - +unexpected_text+: non-whitespace text where only child tags
        #   belong; dropped;
        # - +unknown_value+: an enum attribute outside its set; kept;
        # - +value_clamped+: a number outside its range; clamped;
        # - +invalid_attr+: an attribute that does not parse as its type; dropped;
        # - +missing_attr+: a required attribute that is absent;
        # - +duplicate_tag+: a tag beyond its +max_count+; skipped;
        # - +unclosed_tag+: the reply ended with the outermost tag still open;
        #   closed.
        WARNING_KINDS = %w[unknown_tag unexpected_text unknown_value value_clamped invalid_attr missing_attr
                           duplicate_tag unclosed_tag].freeze

        # A recoverable problem, reported in the event stream. The Rust
        # +ParserWarning+: what kind (one of {WARNING_KINDS}), the tag it
        # concerns, a sentence describing it, and the byte offset.
        ParserWarning = Data.define(:kind, :tag, :detail, :offset) do
          def initialize(kind:, detail:, offset:, tag: nil)
            super(kind: kind.to_s, tag: tag&.to_s, detail: detail.to_s, offset: Integer(offset))
          end

          # @param hash [Hash] the serde shape
          # @return [ParserWarning]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(kind: h.fetch('kind'), tag: h['tag'], detail: h.fetch('detail'), offset: h.fetch('offset'))
          end

          # @return [Hash] the serde shape
          def to_h
            { 'kind' => kind, 'tag' => tag, 'detail' => detail, 'offset' => offset }.compact
          end

          # @return [String]
          def to_s
            "#{detail} at byte #{offset}"
          end
        end

        # A tag opened, with its attributes typed by the grammar, in source
        # order. Attribute warnings, if any, come just before it.
        Open = Data.define(:tag, :attrs, :offset) do
          def initialize(tag:, attrs:, offset:)
            super(tag: tag.to_s, attrs: attrs.to_h.transform_keys(&:to_s).freeze, offset: Integer(offset))
          end

          # @return [String]
          def type
            'open'
          end

          # @return [Hash] the serde shape
          def to_h
            { 'type' => type, 'tag' => tag, 'attrs' => attrs.dup, 'offset' => offset }
          end
        end

        # The complete body of a +raw+ tag, CDATA unwrapped, with the offset
        # just after the opening tag. Comes just before the tag's {Close}.
        Body = Data.define(:tag, :body, :offset) do
          def initialize(tag:, body:, offset:)
            super(tag: tag.to_s, body: body.to_s, offset: Integer(offset))
          end

          # @return [String]
          def type
            'body'
          end

          # @return [Hash] the serde shape
          def to_h
            { 'type' => type, 'tag' => tag, 'body' => body, 'offset' => offset }
          end
        end

        # A tag closed: the same attributes as in {Open}, and for +text+ tags
        # the text (CDATA unwrapped, otherwise as written). The offset is
        # where the closing tag starts.
        Close = Data.define(:tag, :attrs, :text, :offset) do
          def initialize(tag:, attrs:, offset:, text: nil)
            super(tag: tag.to_s, attrs: attrs.to_h.transform_keys(&:to_s).freeze, text: text&.to_s,
                  offset: Integer(offset))
          end

          # @return [String]
          def type
            'close'
          end

          # @return [Hash] the serde shape
          def to_h
            hash = { 'type' => type, 'tag' => tag, 'attrs' => attrs.dup }
            hash['text'] = text unless text.nil?
            hash['offset'] = offset
            hash
          end
        end

        # A recoverable problem, in the event stream.
        Warning = Data.define(:warning) do
          # @return [String]
          def type
            'warning'
          end

          # @return [String] the warning's kind
          def kind
            warning.kind
          end

          # @return [Integer]
          def offset
            warning.offset
          end

          # @return [Hash] the serde shape: +type+ and the warning's fields
          def to_h
            { 'type' => type }.merge(warning.to_h)
          end
        end

        # Reads one event's serde shape, the Rust +TaggedEvent+ tagged by
        # +type+.
        #
        # @param hash [Hash]
        # @return [Open, Body, Close, Warning]
        def self.event_from_h(hash)
          h = hash.transform_keys(&:to_s)
          case h.fetch('type')
          when 'open' then Open.new(tag: h.fetch('tag'), attrs: h.fetch('attrs'), offset: h.fetch('offset'))
          when 'body' then Body.new(tag: h.fetch('tag'), body: h.fetch('body'), offset: h.fetch('offset'))
          when 'close'
            Close.new(tag: h.fetch('tag'), attrs: h.fetch('attrs'), text: h['text'], offset: h.fetch('offset'))
          when 'warning' then Warning.new(warning: ParserWarning.from_h(h.except('type')))
          else raise ArgumentError, "unknown tagged event #{h['type'].inspect}"
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
