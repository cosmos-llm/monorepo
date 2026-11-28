# frozen_string_literal: true

require 'json'
require 'cosmos/llm/message'

module Cosmos
  module Llm
    # How much of the context window tool results may take, per result and
    # per request. A {Chat} with one ({Chat#with_context_budget}) fits the
    # history to it just before each request is rendered ({#fit}); the
    # transcript ({Chat#messages}) is never changed, so a later request
    # with a larger budget, or a person reading the chat, still sees
    # every result whole.
    #
    # - +per_result+: a tool result longer than this is cut to its head
    #   and tail, on line boundaries where it can, with a marker line
    #   saying how much was left out ({.truncate}). A result a tool
    #   already spilled to a file (a JSON object with +"spilled": true+,
    #   as the preset file tools return) is left alone.
    # - +per_request+: when the request would take more than this, the
    #   oldest tool results the model has already seen are left out of the
    #   request, each replaced by a one-line note ({LEFT_OUT}). They go in
    #   steps of +step+ results, so the cut point (and with it the prompt
    #   cache prefix) moves only every few rounds. When that is not enough,
    #   the results of the latest round are cut to share what room is left.
    #
    # Both are a share of the window (a Float above 0 and at most 1) or a
    # number of tokens (an Integer above 1). +window+ is the context window
    # in tokens; without one the chat reads the model registry
    # ({ModelInfo#context_window}), and a share with no window to take it
    # of does nothing. Sizes are estimated at +chars_per_token+ characters
    # a token (default 4, as the Rust +CharsEstimator+), an image or other
    # media block at {MEDIA_TOKENS}.
    #
    # Mirrors ruby_llm's +with_context_budget+, and the Rust 180 output
    # limits (+Truncate::HeadTail+) applied to the request instead of the
    # stored result. Summarizing the history (Rust 170) is not done here.
    #
    # @example
    #   budget = Cosmos::Llm::ContextBudget.new(per_result: 0.1, per_request: 0.6)
    #   budget.fit(chat.messages, window: 128_000).messages
    ContextBudget = Data.define(:per_result, :per_request, :window, :step, :chars_per_token) do
      def initialize(per_result: nil, per_request: nil, window: nil, step: ContextBudget::DEFAULT_STEP,
                     chars_per_token: ContextBudget::DEFAULT_CHARS_PER_TOKEN)
        if per_result.nil? && per_request.nil?
          raise ArgumentError, 'a context budget takes per_result:, per_request:, or both'
        end

        super(per_result: ContextBudget.limit(:per_result, per_result),
              per_request: ContextBudget.limit(:per_request, per_request),
              window: ContextBudget.positive(:window, window), step: ContextBudget.positive(:step, step),
              chars_per_token: ContextBudget.positive(:chars_per_token, chars_per_token))
      end

      # A budget from what a caller passes: a {ContextBudget}, its {#to_h},
      # or nil / false (none).
      #
      # @param value [ContextBudget, Hash, nil, false]
      # @return [ContextBudget, nil]
      def self.coerce(value)
        case value
        when nil, false then nil
        when ContextBudget then value
        when Hash then new(**value.transform_keys(&:to_sym).slice(*members))
        else raise ArgumentError, "not a context budget: #{value.inspect}"
        end
      end

      # @param hash [Hash] the {#to_h} shape
      # @return [ContextBudget]
      def self.from_h(hash) = coerce(hash)

      # @api private
      def self.limit(name, value)
        return nil if value.nil?
        return value if value.is_a?(Integer) && value > 1
        return value.to_f if value.is_a?(Numeric) && value.positive? && value <= 1

        raise ArgumentError, "#{name} must be a share of the window (above 0, at most 1) or a token count above 1"
      end

      # @api private
      def self.positive(name, value)
        return value if value.nil? || (value.is_a?(Integer) && value.positive?)

        raise ArgumentError, "#{name} must be a positive Integer, not #{value.inspect}"
      end

      # Cuts +text+ to at most about +max_chars+ characters: the head and
      # the tail, split by +head_ratio+, each cut back to a line boundary
      # when one is near, around a marker line saying how many characters
      # and lines were left out. Characters, not bytes, so UTF-8 stays
      # whole.
      #
      # A result rendered with untrusted-content blocks keeps them
      # balanced: a block the cut leaves open is closed before the marker
      # and reopened after it ({Envelopes}), so the marker is never inside
      # a block. Room for that comes out of the head and tail.
      #
      # @param text [String]
      # @param max_chars [Integer]
      # @param head_ratio [Float]
      # @return [String] +text+ itself when it fits
      def self.truncate(text, max_chars, head_ratio: 0.5)
        return text if text.length <= max_chars

        key = ContextBudget::Envelopes.key_in(text)
        room = [max_chars - ContextBudget::MARKER_ROOM - ContextBudget::Envelopes.room(key), 0].max
        head, tail = head_and_tail(text, room, head_ratio)
        omitted = marker(text[head.length...(text.length - tail.length)])
        ContextBudget::Envelopes.repair_cut(key, head, tail).join(omitted)
      end

      # The head and tail that share +room+ characters.
      #
      # @api private
      def self.head_and_tail(text, room, head_ratio)
        head = line_head(text, (room * head_ratio).floor)
        [head, line_tail(text, room - head.length)]
      end

      # @api private
      def self.marker(omitted) = format(ContextBudget::TRUNCATED, chars: omitted.length, lines: omitted.count("\n"))

      # The first +size+ characters, back to the last line break in their
      # second half.
      #
      # @api private
      def self.line_head(text, size)
        head = text[0, size]
        cut = head.rindex("\n")
        cut && cut >= size / 2 ? head[0..cut] : head
      end

      # The last +size+ characters, forward to the first line break in
      # their first half.
      #
      # @api private
      def self.line_tail(text, size)
        return '' if size <= 0

        tail = text[-size..]
        cut = tail.index("\n")
        cut && cut < size / 2 ? tail[(cut + 1)..] : tail
      end

      private_class_method :marker, :head_and_tail, :line_head, :line_tail

      # Whether a tool result's text is a stand-in for a result a tool has
      # already saved to a file (+"spilled": true+), which must not be cut
      # again.
      #
      # @param text [String]
      # @return [Boolean]
      def self.spilled?(text)
        return false unless text.start_with?('{') && text.include?('"spilled"')

        parsed = JSON.parse(text)
        parsed.is_a?(Hash) && parsed['spilled'] == true
      rescue JSON::ParserError
        false
      end

      # The limit in tokens for +name+ (+:per_result+ or +:per_request+),
      # or nil when there is none or it is a share with no window.
      #
      # @param name [Symbol]
      # @param window [Integer, nil] the model's window, when {#window} is unset
      # @return [Integer, nil]
      def tokens(name, window: nil)
        value = public_send(name)
        return value if value.is_a?(Integer)

        window = self.window || window
        value && window ? (value * window).floor : nil
      end

      # The history as the request should carry it, and what was cut.
      #
      # @param messages [Array<Message>]
      # @param window [Integer, nil] the model's context window
      # @param fixed_chars [Integer] characters the request spends outside
      #   the history (instructions, tool schemas)
      # @return [ContextBudget::Fit]
      def fit(messages, window: nil, fixed_chars: 0)
        ContextBudget::Fitting.new(self, window, fixed_chars).run(messages)
      end

      # @return [Hash] string keys, defaults left out
      def to_h
        { 'per_result' => per_result, 'per_request' => per_request, 'window' => window,
          'step' => (step unless step == ContextBudget::DEFAULT_STEP),
          'chars_per_token' => (chars_per_token unless chars_per_token == ContextBudget::DEFAULT_CHARS_PER_TOKEN) }
          .compact
      end

      # @return [String]
      def to_json(*args) = to_h.to_json(*args)
    end

    # Tool results the per-request trim leaves out at a time.
    ContextBudget::DEFAULT_STEP = 4
    # The size estimate's characters per token.
    ContextBudget::DEFAULT_CHARS_PER_TOKEN = 4
    # Tokens an image, document or audio block is counted as.
    ContextBudget::MEDIA_TOKENS = 1_600
    # Characters kept free for the truncation marker.
    ContextBudget::MARKER_ROOM = 160
    # The marker line a cut result carries.
    ContextBudget::TRUNCATED = "\n[... %<chars>d characters (%<lines>d lines) left out of this tool result to fit " \
                               "the context budget; ask for a narrower query or a page of it ...]\n"
    # What an earlier result left out of a request reads as.
    ContextBudget::LEFT_OUT = '[This earlier tool result was left out of the request to fit the context budget. ' \
                              'Call the tool again if you need it.]'

    # What {ContextBudget#fit} returns: the messages to send, the ids of
    # the tool calls whose results were cut (+truncated+) or replaced by
    # {ContextBudget::LEFT_OUT} (+left_out+), and the estimated size of the
    # request before and after, in tokens.
    ContextBudget::Fit = Data.define(:messages, :truncated, :left_out, :tokens_before, :tokens_after) do
      # @return [Boolean] whether anything was cut
      def changed? = !(truncated.empty? && left_out.empty?)
    end
  end
end

require 'cosmos/llm/context_budget/envelopes'
require 'cosmos/llm/context_budget/fitting'
