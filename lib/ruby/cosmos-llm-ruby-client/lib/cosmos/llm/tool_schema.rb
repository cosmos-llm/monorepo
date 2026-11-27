# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # The model-facing half of a tool, as plain data: a hash with string keys
    # +name+, +description+ (optional) and +input_schema+ (a JSON Schema).
    #
    # This is the shape the Rust client's +CompletionRequest.tools+ carries
    # (see +lib/rust/cosmos-llm-rust/tests/golden/completion_request.json+),
    # and it is what a {ChatState} stores. Running a tool is not the client's
    # job: {Chat} calls a tool object's +call+ when it has one, and the tool
    # gem owns the definitions.
    #
    # @example
    #   spec = Cosmos::Llm::ToolSchema.normalize(type: 'function',
    #                                            function: { name: 'add', parameters: { type: 'object' } })
    #   spec # => { 'name' => 'add', 'input_schema' => { 'type' => 'object' } }
    #   Cosmos::Llm::ToolSchema.lower([spec], Cosmos::Llm::Protocols::ChatCompletions)
    #   # => [{ 'type' => 'function', 'function' => { 'name' => 'add', 'parameters' => { 'type' => 'object' } } }]
    module ToolSchema
      # Protocols that take the neutral shape as it is. Gemini's lowering
      # reads +input_schema+ itself.
      NEUTRAL_PROTOCOLS = %w[
        Cosmos::Llm::Protocols::AnthropicMessages
        Cosmos::Llm::Protocols::Gemini
      ].freeze

      # The neutral hash for a tool given in any accepted form: an object
      # with +to_anthropic_schema+ (a +Tool::Definition+), an Anthropic-shaped
      # hash, an OpenAI function hash, or a hash with +parameters+.
      #
      # @param tool [Hash, #to_anthropic_schema]
      # @return [Hash] string keys
      # @raise [ArgumentError] for anything else
      def self.normalize(tool)
        tool = tool.to_anthropic_schema if !tool.is_a?(Hash) && tool.respond_to?(:to_anthropic_schema)
        raise ArgumentError, "not a tool: #{tool.inspect}" unless tool.is_a?(Hash)

        hash = JSON.parse(JSON.generate(tool))
        hash = hash['function'] if hash['function'].is_a?(Hash)
        neutral(hash)
      end

      # Tools in the shape the protocol sends: as they are for Anthropic and
      # Gemini, OpenAI function hashes for every other protocol.
      #
      # @param tools [Array<Hash>] neutral hashes
      # @param protocol [Class, nil] a {Protocol} subclass
      # @return [Array<Hash>]
      def self.lower(tools, protocol)
        return tools if protocol && NEUTRAL_PROTOCOLS.include?(protocol.name)

        tools.map do |tool|
          function = { 'name' => tool['name'], 'description' => tool['description'],
                       'parameters' => tool['input_schema'] }.compact
          { 'type' => 'function', 'function' => function }
        end
      end

      # @api private
      def self.neutral(hash)
        name = hash['name']
        raise ArgumentError, "a tool needs a name: #{hash.inspect}" if name.nil? || name.to_s.empty?

        schema = hash['input_schema'] || hash['parameters'] || { 'type' => 'object' }
        { 'name' => name.to_s, 'description' => hash['description'], 'input_schema' => schema }.compact
      end
      private_class_method :neutral
    end
  end
end
