# frozen_string_literal: true

require 'json'
require 'cosmos/llm/message'

module Cosmos
  module Llm
    module Scripted
      # What {Providers::Scripted#completion} returns: the scripted
      # {Message}, read through the same readers a provider response has.
      #
      # - provider-neutral: +text+, +tool_use?+, +tool_calls+ (+{ 'id',
      #   'name', 'input' }+, the id the provider's own), +usage+,
      #   +finish_reason+, +to_message+;
      # - legacy: +choices.first.message.content+ and +.tool_calls+ (the
      #   OpenAI function-call shape), +to_s+, +to_h+.
      class Response
        # One choice, in the chat-completions shape.
        Choice = Struct.new(:message, :finish_reason) do
          def to_s = message.to_s
        end

        # The message of a {Choice}.
        ChoiceMessage = Struct.new(:role, :content, :tool_calls) do
          def to_s = content || ''
        end

        # @return [Message]
        attr_reader :message

        # @param message [Message] an assistant message
        def initialize(message)
          @message = message
        end

        # @return [Message]
        def to_message = message

        # @return [String]
        def text = message.text

        alias to_s text

        # @return [Boolean]
        def tool_use? = message.tool_call?

        # @return [Array<Hash>] +{ 'id', 'name', 'input' }+ per call
        def tool_calls
          message.tool_calls.map { |c| { 'id' => c.provider_id || c.id, 'name' => c.name, 'input' => c.input } }
        end

        # @return [Usage, nil]
        def usage = message.meta[:usage]

        # @return [Hash, nil] the usage in its Rust serde shape
        def raw_usage = usage&.to_h

        # @return [String, nil]
        def finish_reason = message.meta[:finish_reason]

        # @return [String, nil]
        def model = message.meta[:model]

        # @return [Array<Choice>] one choice
        def choices
          calls = tool_calls.map do |c|
            { 'id' => c['id'], 'type' => 'function',
              'function' => { 'name' => c['name'], 'arguments' => JSON.generate(c['input']) } }
          end
          content = text.empty? && !calls.empty? ? nil : text
          [Choice.new(ChoiceMessage.new('assistant', content, calls.empty? ? nil : calls), finish_reason)]
        end

        # @return [Hash] {Message#to_h}
        def to_h = message.to_h
      end
    end
  end
end
