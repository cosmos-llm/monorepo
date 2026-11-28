# frozen_string_literal: true

module Cosmos
  module Llm
    # What a tool returns to end the turn with its own result: the call is
    # answered with +content+, and once every call of the turn has its
    # result the {Chat} stops without asking the model again
    # ({Chat#halted?}). +content+ is anything a tool may return (text, a
    # Hash sent as JSON, content blocks, an outcome).
    #
    # The result message is marked in its +meta+ (+turn_end: "halted"+), so
    # a chat restored from {Chat#to_h} is halted too. The next user message
    # starts a new turn.
    #
    # @example
    #   def call(input)
    #     ticket = Tickets.open(input['summary'])
    #     Cosmos::Llm::ToolHalt.new("Opened #{ticket.id}")
    #   end
    ToolHalt = Data.define(:content) do
      def initialize(content: '')
        super(content: content.nil? ? '' : content)
      end
    end
  end
end
