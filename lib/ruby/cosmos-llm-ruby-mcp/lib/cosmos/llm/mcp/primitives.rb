# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module MCP
      # A resource a server lists (+resources/list+). Read it with
      # {Server#read_resource}.
      Resource = Data.define(:uri, :name, :title, :description, :mime_type, :size) do
        def initialize(uri:, name: nil, title: nil, description: nil, mime_type: nil, size: nil)
          super(uri: uri.to_s, name: name || uri.to_s, title: title, description: description,
                mime_type: mime_type, size: size)
        end

        # @param hash [Hash] a wire entry
        # @return [Resource, nil] nil without a +uri+
        def self.from_mcp(hash)
          return nil unless hash.is_a?(Hash) && hash['uri'].is_a?(String)

          new(uri: hash['uri'], name: hash['name'], title: hash['title'], description: hash['description'],
              mime_type: hash['mimeType'], size: hash['size'])
        end

        # @return [Hash] string keys, nil fields left out
        def to_h = super.transform_keys(&:to_s).compact
      end

      # A family of resources a server describes by an RFC 6570 URI template
      # (+resources/templates/list+).
      ResourceTemplate = Data.define(:uri_template, :name, :title, :description, :mime_type) do
        def initialize(uri_template:, name: nil, title: nil, description: nil, mime_type: nil)
          super(uri_template: uri_template.to_s, name: name || uri_template.to_s, title: title,
                description: description, mime_type: mime_type)
        end

        # @param hash [Hash]
        # @return [ResourceTemplate, nil]
        def self.from_mcp(hash)
          return nil unless hash.is_a?(Hash) && hash['uriTemplate'].is_a?(String)

          new(uri_template: hash['uriTemplate'], name: hash['name'], title: hash['title'],
              description: hash['description'], mime_type: hash['mimeType'])
        end

        # @return [Hash]
        def to_h = super.transform_keys(&:to_s).compact
      end

      # One item of a +resources/read+ result: +text+ or +blob+ (base64).
      ResourceContents = Data.define(:uri, :mime_type, :text, :blob) do
        def initialize(uri:, mime_type: nil, text: nil, blob: nil)
          super
        end

        # @param hash [Hash]
        # @return [ResourceContents, nil]
        def self.from_mcp(hash)
          return nil unless hash.is_a?(Hash)

          new(uri: hash['uri'].to_s, mime_type: hash['mimeType'], text: hash['text'], blob: hash['blob'])
        end

        # @return [Boolean]
        def text? = !text.nil?

        # @return [String, nil] the decoded blob
        def bytes = blob&.unpack1('m')

        # @return [Hash]
        def to_h = super.transform_keys(&:to_s).compact
      end

      # A prompt a server offers (+prompts/list+), with its arguments.
      PromptInfo = Data.define(:name, :title, :description, :arguments) do
        def initialize(name:, title: nil, description: nil, arguments: [])
          super(name: name.to_s, title: title, description: description, arguments: Array(arguments).freeze)
        end

        # @param hash [Hash]
        # @return [PromptInfo, nil]
        def self.from_mcp(hash)
          return nil unless hash.is_a?(Hash) && hash['name'].is_a?(String)

          args = Array(hash['arguments']).filter_map do |arg|
            next unless arg.is_a?(Hash) && arg['name']

            { 'name' => arg['name'].to_s, 'description' => arg['description'], 'required' => arg['required'] == true }
              .compact
          end
          new(name: hash['name'], title: hash['title'], description: hash['description'], arguments: args)
        end

        # @return [Array<String>] the arguments a get must give
        def required_arguments = arguments.select { |a| a['required'] }.map { |a| a['name'] }

        # @return [Hash]
        def to_h = super.transform_keys(&:to_s).compact
      end

      # A rendered prompt (+prompts/get+): its messages as
      # +Cosmos::Llm::Message+s, ready for +Chat#add_message+. Text from a
      # server prompt is the server's, not the user's; it is not fenced,
      # because the caller chose to use it as a prompt.
      PromptResult = Data.define(:description, :messages) do
        # @param result [Hash] the +prompts/get+ result
        # @return [PromptResult]
        def self.from_mcp(result)
          messages = Array(result['messages']).filter_map do |message|
            next unless message.is_a?(Hash) && %w[user assistant].include?(message['role'])

            content = Array(message['content'].is_a?(Array) ? message['content'] : [message['content']])
            blocks = CallResult.to_outcome({ 'content' => content }, source: '', untrusted: false).content
            Cosmos::Llm::Message.new(role: message['role'].to_sym, content: blocks)
          end
          new(description: result['description'], messages: messages.freeze)
        end
      end
    end
  end
end
