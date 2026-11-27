# frozen_string_literal: true

require 'cosmos/llm/protocol'
require 'cosmos/llm/protocols/anthropic_messages'
require 'cosmos/llm/protocols/chat_completions'
require 'cosmos/llm/protocols/gemini'

module Cosmos
  module Llm
    # The 0.x name for message lowering, kept so existing callers work.
    #
    # The lowering now lives on the {Protocol} classes: +Wire::Anthropic+ is
    # {Protocols::AnthropicMessages}, +Wire::ChatCompletions+ is
    # {Protocols::ChatCompletions} and +Wire::Gemini+ is {Protocols::Gemini}
    # (+render+ and +parse+ are class methods there). The helpers below
    # forward to {Protocol}.
    #
    # @deprecated Use {Protocol} and {Protocols}.
    module Wire
      Anthropic = Protocols::AnthropicMessages
      ChatCompletions = Protocols::ChatCompletions
      Gemini = Protocols::Gemini

      # @see Protocol.ir?
      def self.ir?(messages) = Protocol.ir?(messages)

      # @see Protocol.prepare
      def self.prepare(messages, provider:, model:) = Protocol.prepare(messages, provider: provider, model: model)

      # @see Protocol.thinking?
      def self.thinking?(block) = Protocol.thinking?(block)

      # @see Protocol.replayable?
      def self.replayable?(block, provider:, model:) = Protocol.replayable?(block, provider: provider, model: model)

      # @see Protocol.parse_arguments
      def self.parse_arguments(args) = Protocol.parse_arguments(args)

      # @see Protocol.data_url
      def self.data_url(media_type, data) = Protocol.data_url(media_type, data)

      # @see Protocol.unsupported!
      def self.unsupported!(protocol, what) = Protocol.unsupported!(protocol, what)
    end
  end
end
