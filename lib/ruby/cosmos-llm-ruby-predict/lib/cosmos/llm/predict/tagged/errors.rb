# frozen_string_literal: true

require_relative '../errors'

module Cosmos
  module Llm
    module Predict
      # The streaming tagged-reply parser; see +predict/tagged.rb+.
      module Tagged
        # Why a tagged reply could not be parsed. The Rust +TaggedParseError+;
        # each subclass is one of its variants, and {#to_h} is its serde shape
        # (tagged by +type+). Two errors are equal when their shapes are.
        class ParseError < Error
          # @return [String] the serde tag
          def type
            raise NotImplementedError
          end

          # @return [Integer, nil] the byte offset the error points at
          def offset
            nil
          end

          # @return [Hash] the serde shape
          def to_h
            { 'type' => type }.merge(fields)
          end

          # @param other [Object]
          # @return [Boolean]
          def ==(other)
            other.is_a?(ParseError) && other.to_h == to_h
          end
          alias eql? ==

          # @return [Integer]
          def hash
            to_h.hash
          end

          # Reads the serde shape back into an error.
          #
          # @param hash [Hash]
          # @return [ParseError]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            case h.fetch('type')
            when 'malformed' then MalformedError.new(h.fetch('message'), offset: h.fetch('offset'))
            when 'oversize' then OversizeError.new(tag: h['tag'], limit: h.fetch('limit'), offset: h.fetch('offset'))
            when 'missing' then MissingError.new(tag: h.fetch('tag'), parent: h['parent'], offset: h.fetch('offset'))
            when 'empty_body' then EmptyBodyError.new(tag: h.fetch('tag'), offset: h.fetch('offset'))
            when 'strict' then StrictError.new(ParserWarning.from_h(h.fetch('warning')))
            when 'grammar' then GrammarError.new(h.fetch('message'))
            else raise ArgumentError, "unknown tagged parse error #{h['type'].inspect}"
            end
          end

          private

          def fields
            {}
          end
        end

        # The reply breaks the grammar's structure.
        class MalformedError < ParseError
          # @return [String] what is wrong
          attr_reader :detail

          # @param detail [String]
          # @param offset [Integer]
          def initialize(detail, offset:)
            @detail = detail.to_s
            @offset = Integer(offset)
            super("malformed reply at byte #{@offset}: #{@detail}")
          end

          # @return [Integer]
          attr_reader :offset

          # @return [String]
          def type
            'malformed'
          end

          private

          def fields
            { 'message' => detail, 'offset' => offset }
          end
        end

        # A block, or a single tag token, grew past its byte cap.
        class OversizeError < ParseError
          # @return [String, nil] the block's tag, or nil for a tag token
          attr_reader :tag

          # @return [Integer] the cap, in UTF-8 bytes
          attr_reader :limit

          # @return [Integer] where the block or token starts
          attr_reader :offset

          # @param tag [String, nil]
          # @param limit [Integer]
          # @param offset [Integer]
          def initialize(tag:, limit:, offset:)
            @tag = tag&.to_s
            @limit = Integer(limit)
            @offset = Integer(offset)
            subject = @tag ? "<#{@tag}> block" : 'tag'
            super("#{subject} at byte #{@offset} exceeds #{@limit} bytes")
          end

          # @return [String]
          def type
            'oversize'
          end

          private

          def fields
            { 'tag' => tag, 'limit' => limit, 'offset' => offset }
          end
        end

        # A required tag never appeared.
        class MissingError < ParseError
          # @return [String] the missing tag
          attr_reader :tag

          # @return [String, nil] the tag it belongs in, or nil for the top level
          attr_reader :parent

          # @return [Integer] where the parent starts, or the end of the reply
          attr_reader :offset

          # @param tag [String]
          # @param parent [String, nil]
          # @param offset [Integer]
          def initialize(tag:, offset:, parent: nil)
            @tag = tag.to_s
            @parent = parent&.to_s
            @offset = Integer(offset)
            super("#{@parent ? "<#{@parent}>" : 'the reply'} has no <#{@tag}>")
          end

          # @return [String]
          def type
            'missing'
          end

          private

          def fields
            { 'tag' => tag, 'parent' => parent, 'offset' => offset }.compact
          end
        end

        # A tag declared +non_empty+ had a blank body.
        class EmptyBodyError < ParseError
          # @return [String]
          attr_reader :tag

          # @return [Integer] where it starts
          attr_reader :offset

          # @param tag [String]
          # @param offset [Integer]
          def initialize(tag:, offset:)
            @tag = tag.to_s
            @offset = Integer(offset)
            super("<#{@tag}> at byte #{@offset} is empty")
          end

          # @return [String]
          def type
            'empty_body'
          end

          private

          def fields
            { 'tag' => tag, 'offset' => offset }
          end
        end

        # A warning, raised as an error by a strict parser.
        class StrictError < ParseError
          # @return [ParserWarning]
          attr_reader :warning

          # @param warning [ParserWarning]
          def initialize(warning)
            @warning = warning
            super("strict mode: #{warning}")
          end

          # @return [Integer]
          def offset
            warning.offset
          end

          # @return [String]
          def type
            'strict'
          end

          private

          def fields
            { 'warning' => warning.to_h }
          end
        end

        # The grammar itself is inconsistent.
        class GrammarError < ParseError
          # @return [String] what is wrong
          attr_reader :detail

          # @param detail [String]
          def initialize(detail)
            @detail = detail.to_s
            super("invalid grammar: #{@detail}")
          end

          # @return [String]
          def type
            'grammar'
          end

          private

          def fields
            { 'message' => detail }
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
