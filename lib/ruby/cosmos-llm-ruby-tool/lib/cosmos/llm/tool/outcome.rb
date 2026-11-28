# frozen_string_literal: true

require 'json'
require 'cosmos/llm'
require 'cosmos/llm/tool/untrusted'

module Cosmos
  module Llm
    module Tool
      # What one tool call produced, as data: the content the model sees
      # (content blocks, so a result can hold images and documents), whether
      # the call failed, and optional UI-only +display+ data.
      #
      # Mirrors the Rust +ToolOutcome+ (+cosmos-llm-rust-tool/src/events.rs+);
      # {#to_h} is its serde shape (+tests/golden/tool_outcome.json+). The loop
      # turns it into a +Block::ToolResult+.
      #
      # {Outcome.from} reads whatever a tool returned:
      #
      #   an Outcome                kept as it is
      #   a String                  one text block
      #   a content block           that block (+Block::Image+, +Block::Document+, ...)
      #   an Array of Strings and   those blocks, in order (text plus an image)
      #     content blocks
      #   a Hash                    JSON text; +display+ is the Hash; an error when
      #                             it has a truthy +error+ (and no true +success+).
      #                             {UntrustedContent} envelopes in it are rendered
      #                             as keyed untrusted blocks ({Untrusted})
      #   nil                       no content
      #   anything else             JSON for Arrays, +to_s+ otherwise
      #
      # @example A text result
      #   Outcome.from('42').text # => "42"
      # @example Text plus an image
      #   Outcome.from(['The chart:', Cosmos::Llm::Block::Image.base64('image/png', png)])
      # @example A failure the model can recover from
      #   Outcome.from({ error: 'no such city' }).is_error # => true
      Outcome = Data.define(:content, :is_error, :display) do # rubocop:disable Lint/DataDefineOverride
        def initialize(content: [], is_error: false, display: nil)
          super(content: Cosmos::Llm::Block.coerce_list(content), is_error: is_error ? true : false,
                display: display)
        end

        # A successful text outcome.
        #
        # @return [Outcome]
        def self.text(text) = new(content: text.to_s)

        # A failed outcome. A String is sent as it is; a Hash as JSON.
        #
        # @param message [String, Hash]
        # @return [Outcome]
        def self.error(message)
          message.is_a?(Hash) ? from(message, is_error: true) : new(content: message.to_s, is_error: true)
        end

        # The structured error for an exception a tool raised: JSON
        # +{"error": message}+, with +type+ naming the exception class unless
        # it is one of the tool gem's own errors.
        #
        # @param error [Exception]
        # @return [Outcome]
        def self.raised(error)
          body = { 'error' => error.message }
          body['type'] = error.class.name unless error.is_a?(Tool::Error)
          from(body, is_error: true)
        end

        # The outcome a tool's return value stands for (see the table above).
        #
        # @param value [Object] what the tool returned
        # @param is_error [Boolean, nil] force the error flag; nil infers it
        # @return [Outcome]
        def self.from(value, is_error: nil)
          case value
          when Outcome then is_error.nil? ? value : value.with(is_error: is_error)
          when Hash, UntrustedContent
            display = JSON.parse(JSON.generate(value))
            error = is_error.nil? ? error_hash?(display) : is_error
            new(content: json_text(display), is_error: error, display: display)
          else new(content: content_of(value), is_error: is_error)
          end
        end

        # The text the model reads for a JSON result: the result as JSON, or,
        # when it holds {UntrustedContent} envelopes, their keyed rendering
        # ({Untrusted.render_tool_value}).
        #
        # @param value [Object] JSON data
        # @return [String]
        def self.json_text(value)
          Untrusted.contains?(value) ? Untrusted.render_tool_value(value).text : JSON.generate(value)
        end

        # Reads the Rust serde shape.
        #
        # @param hash [Hash]
        # @return [Outcome]
        def self.from_h(hash)
          get = ->(key) { hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym] }
          new(content: Array(get[:content]), is_error: get[:is_error], display: get[:display])
        end

        # @api private
        def self.content_of(value)
          case value
          when nil then []
          when String then value
          when Array
            blocks = value.all? { |v| v.is_a?(String) || Cosmos::Llm::Block.block?(v) }
            blocks ? value.reject { |v| v.is_a?(String) && v.empty? } : json_text(JSON.parse(JSON.generate(value)))
          else Cosmos::Llm::Block.block?(value) ? [value] : value.to_s
          end
        end

        # @api private
        def self.error_hash?(hash)
          !hash['error'].nil? && hash['error'] != false && hash['success'] != true
        end
        private_class_method :content_of, :error_hash?

        # @return [String] the text blocks, joined
        def text = content.grep(Cosmos::Llm::Block::Text).map(&:text).join

        # Whether the call failed, for the loop guard: an error, or +display+
        # whose +success+ is false or whose integer +exit_code+ is not zero.
        # A shell tool's non-zero exit is a normal result the model reads,
        # and still a failure here (as Rust +ToolOutcome::failed+).
        #
        # @return [Boolean]
        def failed?
          return true if is_error
          return false unless display.is_a?(Hash)

          code = display['exit_code']
          display['success'] == false || (code.is_a?(Integer) && !code.zero?)
        end

        # Whether any block is not text (an image, a document).
        #
        # @return [Boolean]
        def multimodal? = content.any? { |b| !b.is_a?(Cosmos::Llm::Block::Text) }

        # The Rust serde shape: +content+, +is_error+, and +display+ when set.
        #
        # @return [Hash] string keys
        def to_h
          hash = { 'content' => content.map(&:to_h), 'is_error' => is_error }
          hash['display'] = display unless display.nil?
          hash
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
