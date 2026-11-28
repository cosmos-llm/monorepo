# frozen_string_literal: true

require 'json'
require 'cosmos/llm'
require 'cosmos/llm/tool'

module Cosmos
  module Llm
    module MCP
      # Lowers an MCP +tools/call+ result into a +Tool::Outcome+, the result
      # the model sees.
      #
      # | MCP content                 | becomes                                        |
      # |-----------------------------|------------------------------------------------|
      # | +text+                      | text                                           |
      # | +image+                     | a +Block::Image+ (base64, as sent)             |
      # | +resource+ with +text+      | its text                                       |
      # | +resource+ with +blob+      | a line naming the resource                     |
      # | +resource_link+             | a line with its URI                            |
      # | +audio+, anything else      | a line saying what was left out                |
      # | no text, +structuredContent+| that, as JSON                                  |
      #
      # The text is the server's, so by default it is rendered as one
      # {Untrusted} block whose source is +mcp:<server>/<tool>+, and images
      # follow it. +isError: true+ makes an error outcome; +structuredContent+
      # is kept as the outcome's +display+. The text joins as the Rust
      # +call_result_text+ joins it: one part per line.
      module CallResult
        # @param result [Hash] the +tools/call+ result
        # @param source [String] where the text came from
        # @param untrusted [Boolean] fence the text (the default)
        # @return [Cosmos::Llm::Tool::Outcome]
        def self.to_outcome(result, source:, untrusted: true)
          result = {} unless result.is_a?(Hash)
          texts, others = parts(result)
          text = texts.join("\n")
          text = Untrusted.render(source, text) if untrusted && !text.empty?
          content = text.empty? ? others : [text, *others]
          structured = result['structuredContent']
          Tool::Outcome.new(content: content, is_error: result['isError'] == true,
                            display: structured.is_a?(Hash) ? structured : nil)
        end

        # The text parts and the other blocks of a result.
        #
        # @api private
        def self.parts(result)
          texts = []
          others = []
          Array(result['content']).each do |block|
            lowered = lower(block)
            lowered.is_a?(String) ? texts << lowered : others << lowered
          end
          texts << JSON.generate(result['structuredContent']) if texts.empty? && result.key?('structuredContent')
          [texts, others]
        end

        # @api private
        def self.lower(block)
          return JSON.generate(block) unless block.is_a?(Hash)

          case block['type']
          when 'text' then block['text'].to_s
          when 'image' then image(block)
          when 'resource' then resource(block['resource'] || {})
          when 'resource_link' then "[resource link: #{[block['uri'], block['name']].compact.join(' ')}]"
          when 'audio' then "[audio (#{block['mimeType'] || 'unknown type'}) left out]"
          else "[#{block['type'] || 'unknown'} content left out]"
          end
        end

        # @api private
        def self.image(block)
          return '[image without data left out]' unless block['data'].is_a?(String)

          Cosmos::Llm::Block::Image.new(
            source: Cosmos::Llm::Block::Source.base64(block['mimeType'] || 'image/png', block['data'])
          )
        end

        # @api private
        def self.resource(resource)
          return resource['text'].to_s if resource.key?('text')

          "[resource #{resource['uri']} (#{resource['mimeType'] || 'binary'}) left out]"
        end
        private_class_method :parts, :lower, :image, :resource
      end
    end
  end
end
