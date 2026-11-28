# frozen_string_literal: true

require 'json'
require 'cosmos/llm/errors'
require 'cosmos/llm/protocol_errors'
require 'cosmos/llm/message'
require 'cosmos/llm/completion_request'
require 'cosmos/llm/response_schema'
require 'cosmos/llm/tool_choice'
require 'cosmos/llm/stream_chunk'
require 'cosmos/llm/stream_accumulator'
require 'cosmos/llm/embedding'

module Cosmos
  module Llm
    # How to talk to a family of APIs: IR in, wire JSON out, and back.
    #
    # A protocol is stateless. It knows nothing about base URLs, keys or
    # connections; that is the {Provider}'s job. Each operation has three
    # seams:
    #
    # - +render_*+ turns IR into a request body,
    # - +*_path+ (and +*_query+) names the endpoint, relative to the
    #   provider's base URL,
    # - +parse_*+ / +wrap_*+ turn a parsed response body back into IR, or
    #   into the response objects the client has always returned.
    #
    # Operations are +:chat+, +:stream+, +:embed+ and +:models+. A protocol
    # lists the ones it serves in {.operations}; a provider asked for any
    # other raises +NotImplementedError+ naming itself and the operation.
    #
    # The class methods are the lowering rules every protocol shares: a
    # thinking block is replayed only to the model that produced it
    # ({.replayable?}), so switching models mid-chat never sends a foreign
    # signature.
    #
    # @example A protocol for a new wire format
    #   class MyProtocol < Cosmos::Llm::Protocol
    #     def self.operations = %i[chat]
    #     def render_chat(request, provider:, stream: false) = request.to_options
    #     def chat_path(_model, stream: false) = 'v1/generate'
    #     def wrap_chat(body, provider:) = MyResponse.new(body)
    #   end
    class Protocol
      include ResponseSchema::ProtocolSupport
      include ProtocolErrors
      include ToolChoiceLowering

      # @return [Array<Symbol>] the operations this protocol serves
      def self.operations = []

      # Whether this protocol lowers {Message} values in +messages+ itself.
      # When false, {Client} lowers them to chat-completions hashes first.
      #
      # @return [Boolean]
      def self.renders_messages? = true

      # @return [String] a human name for error messages
      def self.label = name.to_s.split('::').last

      # Classes a provider may expose under its own legacy names, keyed by
      # suffix (+'Response'+ becomes +GroqResponse+). See
      # {Provider.legacy_constants}.
      #
      # @return [Hash{String => Class}]
      def self.legacy_classes = {}

      # @param response_class [Class, nil] the chat response class to wrap
      #   bodies in, for a provider that adds readers of its own
      def initialize(response_class: nil)
        @response_class = response_class
      end

      # @return [Boolean] whether +operation+ is served
      def supports?(operation) = self.class.operations.include?(operation)

      # Options of +operation+ this wire format cannot carry. They raise
      # {UnsupportedParameterError} before anything is sent, instead of
      # being dropped or sent to a provider that rejects them.
      #
      # @param _operation [Symbol]
      # @return [Array<String>]
      def rejected_options(_operation) = []

      # For a protocol that sends only the options it knows, the full list
      # of them for +operation+: every other option in the request raises
      # {UnsupportedParameterError}, since it would be dropped. nil (the
      # default) means options the protocol does not know are sent as they
      # are.
      #
      # @param _operation [Symbol]
      # @return [Array<String>, nil]
      def accepted_options(_operation) = nil

      # Whether this protocol lowers {CompletionRequest#reasoning}. One that
      # does not raises for any reasoning but {Reasoning.off}, rather than
      # drop it. Cache hints ({CompletionRequest#cache_tools}, +cache+ on
      # messages and blocks) are hints: a protocol without them ignores them.
      #
      # @return [Boolean]
      def lowers_reasoning? = false

      # Raises for the first option in +request+ this protocol cannot send,
      # and for a {ToolChoice} the request's tools cannot satisfy.
      #
      # @param operation [Symbol]
      # @param request [CompletionRequest]
      # @param provider [String, nil] slug, for the message
      # @raise [UnsupportedParameterError]
      # @raise [InvalidToolChoiceError]
      # @return [void]
      def check_options!(operation, request, provider: nil)
        bad = unsendable_option(operation, checked_option_keys(request)) || unsendable_feature(request, provider)
        raise UnsupportedParameterError.new(bad, provider: provider, operation: operation) if bad
      end

      # The first of the request's response format, reasoning and tool
      # choice this protocol cannot send.
      #
      # @api private
      def unsendable_feature(request, provider)
        bad = rejected_response_format(request)
        bad ||= 'reasoning' if request.reasoning&.on? && !lowers_reasoning?
        bad || unsendable_tool_choice(request, provider: provider)
      end

      # The first of +keys+ that {#rejected_options} lists, or that
      # {#accepted_options} leaves out.
      #
      # @param operation [Symbol]
      # @param keys [Array<String>]
      # @return [String, nil]
      def unsendable_option(operation, keys)
        accepted = accepted_options(operation)
        (rejected_options(operation) & keys).first || (accepted && (keys - accepted).first)
      end

      # --- chat ---------------------------------------------------------

      # @param request [CompletionRequest]
      # @param provider [String] the slug of the provider the request goes to
      # @param stream [Boolean]
      # @return [Hash] the request body
      def render_chat(_request, **)
        unsupported!(:chat)
      end

      # @param model [String, nil]
      # @param stream [Boolean]
      # @return [String] the path, relative to the provider's base URL
      def chat_path(_model, **)
        unsupported!(:chat)
      end

      # @param stream [Boolean]
      # @return [Hash] query parameters the endpoint needs
      def chat_query(**) = {}

      # Wraps a parsed body in the response object callers have always had
      # (+choices+, +text+, +tool_calls+, +usage+, +to_message+).
      #
      # @param body [Hash]
      # @param provider [String]
      def wrap_chat(_body, **)
        unsupported!(:chat)
      end

      # @param body [Hash]
      # @param provider [String]
      # @return [Message] the assistant turn
      def parse_chat(body, provider:) = wrap_chat(body, provider: provider).to_message

      # --- stream -------------------------------------------------------

      # Per-stream scratch state for {#parse_stream_event}: a protocol that
      # must remember something between events (Anthropic's block indices,
      # the model name) keeps it here, so the protocol itself stays
      # stateless.
      #
      # @return [Hash]
      def stream_state = {}

      # Parses one server-sent event into zero or more {StreamChunk}s.
      #
      # The default reads the text of {#wrap_stream_event}'s legacy object,
      # for protocols that stream only text.
      #
      # @param event [Hash] the parsed event data
      # @param state [Hash] from {#stream_state}, the same for every event of
      #   one stream
      # @return [Array<StreamChunk>]
      def parse_stream_event(event, _state = {}) = [StreamChunk.text(wrap_stream_event(event).to_s)].reject(&:empty?)

      # The error an event carries in place of data, if any: a bare
      # +{"error": ...}+ object, which OpenAI-compatible APIs, Anthropic
      # (+type: "error"+) and Gemini all send mid-stream.
      #
      # @param event [Hash]
      # @return [Hash, nil] the error object (+message+, +type+, +code+, ...)
      def stream_error(event)
        error = event['error'] if event.is_a?(Hash)
        error.nil? || error.is_a?(Hash) ? error : { 'message' => error.to_s }
      end

      # The assistant message a finished stream amounts to. A protocol whose
      # parsed messages name a fixed provider (Anthropic, Gemini) passes that
      # instead of the slug.
      #
      # @param acc [StreamAccumulator]
      # @param state [Hash] from {#stream_state}; +:model+ names the model
      # @param provider [String] the provider slug, recorded in +meta+ and on
      #   thinking origins
      # @return [Message]
      def stream_message(acc, state, provider:) = acc.to_message(provider: provider, model: state[:model])

      # Wraps one parsed server-sent event in the chunk object streaming
      # used to yield.
      #
      # @deprecated {Provider#stream} yields {StreamChunk}s; see
      #   {#parse_stream_event}.
      # @param event [Hash]
      def wrap_stream_event(_event)
        unsupported!(:stream)
      end

      # --- embeddings -----------------------------------------------------

      # @param model [String]
      # @param input [String, Array<String>]
      # @param options [Hash] +dimensions:+ and provider options
      # @return [Hash] the request body
      def render_embed(**)
        unsupported!(:embed)
      end

      # @param model [String]
      # @param batch [Boolean] whether the input is an Array
      # @return [String]
      def embed_path(_model, **) = unsupported!(:embed)

      # Wraps a parsed body in the response object +embed+ has always
      # returned (+embedding+, +embeddings+, +usage+, +to_embedding+).
      #
      # @param body [Hash]
      def wrap_embed(_body) = unsupported!(:embed)

      # @param body [Hash]
      # @param model [String, nil] the model asked for
      # @param provider [String, nil]
      # @return [Embedding]
      def parse_embed(body, model: nil, provider: nil) = wrap_embed(body).to_embedding(model: model, provider: provider)

      # --- models ---------------------------------------------------------

      # @return [String]
      def models_path = unsupported!(:models)

      # @param body [Hash]
      # @return [Array<String>]
      def parse_models(_body)
        unsupported!(:models)
      end

      # --- shared lowering rules -----------------------------------------

      # Whether a list of messages holds any {Message} values, which is how a
      # protocol tells an IR request from a legacy hash one.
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

      # Whether this protocol can send an image, document or audio block as
      # it is ({Attachment::Preparer} reads it before rendering):
      #
      # - +:native+: it can;
      # - +:fetch+: it could if the bytes were inline (a URL the API does
      #   not fetch), so the client fetches it;
      # - +:unsupported+: it cannot, whatever the source; converters may
      #   turn it into text.
      #
      # The default is +:native+: a protocol that says nothing renders what
      # it can and raises for the rest.
      #
      # @param _block [Block::Image, Block::Document, Block::Audio]
      # @return [Symbol]
      def self.media_support(_block) = :native

      # The answer {.media_support} gives for +block+ from a table of the
      # MIME types the API takes and the source kinds it reads.
      #
      # @param block [Block::Image, Block::Document, Block::Audio]
      # @param types [Array<String>, Proc] MIME types taken (a +nil+ type is
      #   taken only from a file id or a URL when +untyped+ is true)
      # @param sources [Array<Symbol>] source kinds read as they are
      # @param inline [Boolean] whether base64 would do when the source is a URL
      # @param untyped [Boolean] whether a URL or file id with no type is taken
      # @return [Symbol]
      # @api private
      def self.media_from(block, types:, sources:, inline: true, untyped: true)
        src = block.source
        mime = Attachment::MimeType.normalize(Attachment::Preparer.mime_type(block))
        known = mime && (types.respond_to?(:call) ? types.call(mime) : types.include?(mime))
        return :unsupported if known == false
        return :native if sources.include?(src.kind) && (known || (untyped && src.kind != :base64))
        return :fetch if src.kind == :url && inline && sources.include?(:base64)

        :unsupported
      end

      # Raises {UnsupportedAttachmentError} for a block +protocol+ cannot
      # carry.
      #
      # @param protocol [String] the protocol's label
      # @param block [Object]
      # @param what [String] what is missing
      # @raise [UnsupportedAttachmentError]
      def self.unsupported_attachment!(protocol, block, what)
        mime = block.respond_to?(:source) ? Attachment::Preparer.mime_type(block) : nil
        raise UnsupportedAttachmentError.new(mime, reason: "#{protocol} cannot carry #{what}")
      end

      private

      def unsupported!(operation)
        raise NotImplementedError, "#{self.class.label} does not support #{operation}"
      end
    end

    # The protocols that ship with the gem.
    module Protocols
    end
  end
end
