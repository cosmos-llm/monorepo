# frozen_string_literal: true

require 'json'
require 'cosmos/llm/errors'
require 'cosmos/llm/message'

module Cosmos
  module Llm
    # Lowering between the {Message} IR and provider wire JSON.
    #
    # Each submodule is stateless: +render+ turns messages into the request
    # fields a provider expects, and +parse+ turns a parsed response body into
    # an assistant {Message}.
    #
    # - {Wire::Anthropic}: Anthropic Messages.
    # - {Wire::ChatCompletions}: OpenAI chat completions, and every provider
    #   that speaks it.
    # - {Wire::Gemini}: Google +generateContent+.
    #
    # The shared rule lives here: a thinking block is replayed only to the
    # model that produced it ({.replayable?}), so switching models mid-chat
    # never sends a foreign signature.
    module Wire
      # Whether a list of messages holds any {Message} values, which is how a
      # provider tells an IR request from a legacy hash one.
      #
      # @param messages [Object]
      # @return [Boolean]
      def self.ir?(messages)
        messages.is_a?(Array) && messages.any?(Message)
      end

      # Coerces every message and drops thinking that may not be replayed to
      # +provider+ / +model+.
      #
      # @param messages [Array<Message, Hash>]
      # @param provider [String] slug of the provider the request goes to
      # @param model [String, nil] model the request goes to
      # @return [Array<Message>]
      def self.prepare(messages, provider:, model:)
        messages.map do |value|
          msg = Message.coerce(value)
          next msg unless msg.role == :assistant

          kept = msg.content.reject { |b| thinking?(b) && !replayable?(b, provider: provider, model: model) }
          kept.size == msg.content.size ? msg : msg.with(content: kept)
        end
      end

      # @return [Boolean] whether +block+ is thinking or redacted thinking
      def self.thinking?(block)
        block.is_a?(Block::Thinking) || block.is_a?(Block::RedactedThinking)
      end

      # Whether a thinking block may be sent to +provider+ / +model+.
      #
      # A block with no origin replays as it is. One with an origin replays
      # only to the same provider and model. Model ids compare after dropping
      # a date or +-latest+ suffix, since a response names the dated model
      # where the request may have used the undated alias.
      #
      # @return [Boolean]
      def self.replayable?(block, provider:, model:)
        origin = block.origin
        return true if origin.nil?
        return false if origin.provider && origin.provider != provider.to_s
        return true if origin.model.nil? || model.nil?

        same_model?(origin.model, model.to_s)
      end

      # @api private
      def self.same_model?(left, right)
        base = ->(id) { id.sub(/-(\d{8}|latest)\z/, '') }
        left == right || base[left] == base[right]
      end

      # Parses a JSON-string tool argument list, as OpenAI sends it.
      # Malformed or empty arguments become an empty hash.
      #
      # @param args [String, Hash, nil]
      # @return [Hash]
      def self.parse_arguments(args) = Block.parse_arguments(args)

      # A +data:+ URL for a base64 source.
      #
      # @return [String]
      def self.data_url(media_type, data)
        "data:#{media_type};base64,#{data}"
      end

      # Raises for a block a protocol cannot carry, naming both.
      #
      # @raise [InvalidRequestError]
      def self.unsupported!(protocol, what)
        raise InvalidRequestError, "#{protocol} cannot carry #{what}"
      end
    end
  end
end

require 'cosmos/llm/wire/anthropic'
require 'cosmos/llm/wire/chat_completions'
require 'cosmos/llm/wire/gemini'
