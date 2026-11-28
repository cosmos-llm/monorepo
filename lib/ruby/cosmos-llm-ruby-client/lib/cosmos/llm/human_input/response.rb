# frozen_string_literal: true

require 'json'
require 'cosmos/llm/errors'

module Cosmos
  module Llm
    # The answer to a {HumanInputRequest} and who supplied it. Mirrors the
    # Rust +HumanInputResponse+: +values+ (nil when the question was
    # skipped) and +responded_by+, one of +:user+, +:cache+ (an earlier
    # answer to the same question and schema, in scope), +:default+ (nobody
    # could be asked, so the request's default) or +:timeout+ (nobody
    # answered in time: the default, or nothing).
    #
    # @example
    #   Cosmos::Llm::HumanInputResponse.new(values: true, responded_by: :user).to_h
    #   # => { "values" => true, "responded_by" => "user" }
    HumanInputResponse = Data.define(:values, :responded_by) do
      def initialize(responded_by:, values: nil)
        by = responded_by.to_sym
        raise ArgumentError, "unknown responded_by #{by.inspect}" unless HumanInputResponse::BY.include?(by)

        super(values: values.nil? ? nil : JSON.parse(JSON.generate(values)).freeze, responded_by: by)
      end

      # The response for a request skipped on timeout.
      #
      # @return [HumanInputResponse]
      def self.skipped = new(responded_by: :timeout)

      # @param hash [Hash] string or symbol keys
      # @return [HumanInputResponse]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(values: hash['values'], responded_by: hash.fetch('responded_by'))
      end

      # What {HumanInput.ask} returns for it: the values, a Hash with symbol
      # keys for a form.
      #
      # @return [Object, nil]
      def value = values.is_a?(Hash) ? values.transform_keys(&:to_sym) : values

      # @return [Hash] string keys, in the Rust serde shape
      def to_h = { 'values' => values, 'responded_by' => responded_by.to_s }
    end

    HumanInputResponse::BY = %i[user cache default timeout].freeze

    # Why a {HumanInputRequest} got no usable answer. Mirrors the Rust
    # +InputError+ (tagged by +type+): +:declined+ (+reason+),
    # +:timed_out+ (+after_ms+), +:unavailable+, +:invalid+ (+message+) or
    # +:interrupted+. {#to_s} reads as the Rust +Display+.
    #
    # @example
    #   Cosmos::Llm::InputError.new(type: :timed_out, after_ms: 5).to_s # => "no answer within 5 ms"
    InputError = Data.define(:type, :reason, :after_ms, :message) do
      def initialize(type:, reason: nil, after_ms: nil, message: nil)
        type = type.to_sym
        raise ArgumentError, "unknown input error #{type.inspect}" unless InputError::TYPES.include?(type)

        super(type: type, reason: reason&.to_s, after_ms: after_ms&.to_i, message: message&.to_s)
      end

      # @param hash [Hash] string or symbol keys
      # @return [InputError]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(type: hash.fetch('type'), reason: hash['reason'], after_ms: hash['after_ms'], message: hash['message'])
      end

      # @return [Hash] string keys, in the Rust serde shape
      def to_h
        hash = { 'type' => type.to_s }
        hash['reason'] = reason if type == :declined && reason
        hash['after_ms'] = after_ms.to_i if type == :timed_out
        hash['message'] = message.to_s if type == :invalid
        hash
      end

      # @return [String]
      def to_s
        case type
        when :declined then "the user declined to answer#{": #{reason}" if reason}"
        when :timed_out then "no answer within #{after_ms.to_i} ms"
        when :unavailable then 'no one is available to answer, and the question has no default'
        when :invalid then "the answer does not match the schema: #{message}"
        else 'interrupted while waiting for an answer'
        end
      end
    end

    InputError::TYPES = %i[declined timed_out unavailable invalid interrupted].freeze

    # Raised by {HumanInput.ask} when a question was settled without a
    # usable answer: it timed out under +on_timeout: :abort+ (or +:default+
    # with no default), or nobody can be asked and it has no default. In a
    # tool it fails the call, so the model reads why.
    class HumanInputError < LocalError
      # @return [InputError]
      attr_reader :error

      # @return [String, nil] the question's id
      attr_reader :request_id

      # @param error [InputError]
      # @param request_id [String, nil]
      def initialize(error, request_id: nil)
        @error = error
        @request_id = request_id
        super(error.to_s)
      end
    end
  end
end
