# frozen_string_literal: true

require 'cosmos/llm/usage'

module Cosmos
  module Llm
    # The result of an extraction request, as data: one typed answer per
    # requested field.
    #
    # Extraction models (Cloudflare's Clairic) take a text +state+ and a set
    # of typed +fields+ and return a value for each field, or nil when the
    # input does not determine it. They are not chat models: there are no
    # messages and no generated prose.
    #
    # - +answers+: an {Answer} per field, keyed by field name (a String).
    # - +model+: the model that answered, as the response names it
    #   (+clairic-27b+), else the one asked for.
    # - +provider+: the provider slug.
    # - +usage+: a {Usage}; +prompt_tokens+ counts every input token across
    #   the model's passes, which is what Cloudflare bills.
    # - +truncated+: true when any answer is invalid or incomplete.
    # - +state_text+: the text spans index into, when asked for with
    #   +options: { return_state_text: true }+.
    #
    # The Rust counterpart is +cosmos_llm::Extraction+. Its answers keep the
    # provider's extra keys flattened beside +value+ rather than under
    # +raw+, so the two serialize differently.
    #
    # @example
    #   x = Cosmos::Llm.new(:cloudflare).extract(
    #     state: 'Invoice #42, total due $1,234.50 by March 3.',
    #     fields: { total: { type: 'number', decimals: 2 }, due: { type: 'date' } }
    #   )
    #   x[:total]          # => 1234.5
    #   x.answer(:due).guess
    #   x.values           # => { "total" => 1234.5, "due" => "2026-03-03" }
    Extraction = Data.define(:answers, :model, :provider, :usage, :truncated, :state_text) do
      def initialize(answers:, model: nil, provider: nil, usage: nil, truncated: false, state_text: nil) # rubocop:disable Metrics/ParameterLists
        answers = answers.to_h do |name, answer|
          answer = Extraction::Answer.from_h(answer.merge('name' => name.to_s)) if answer.is_a?(Hash)
          [name.to_s, answer]
        end
        usage = Usage.coerce(usage) unless usage.nil?
        super(answers: answers.freeze, model: model&.to_s, provider: provider&.to_s, usage: usage,
              truncated: truncated == true, state_text: state_text)
      end

      # @param hash [Hash] string or symbol keys, as {#to_h} writes it
      # @return [Extraction]
      def self.from_h(hash)
        get = ->(k) { hash.fetch(k.to_s) { hash[k] } }
        new(answers: get[:answers] || {}, model: get[:model], provider: get[:provider], usage: get[:usage],
            truncated: get[:truncated], state_text: get[:state_text])
      end

      # @param name [String, Symbol]
      # @return [Object, nil] the field's value; nil when the input does
      #   not determine it or the field was not asked for
      def [](name) = answer(name)&.value

      # @param name [String, Symbol]
      # @return [Answer, nil]
      def answer(name) = answers[name.to_s]

      # @return [Hash{String => Object}] every field's value
      def values = answers.transform_values(&:value)

      # @return [Integer, nil] input tokens billed
      def tokens = usage&.prompt_tokens

      def truncated? = truncated

      # @return [Hash] string keys, nil fields left out
      def to_h
        { 'answers' => answers.transform_values(&:to_h), 'model' => model, 'provider' => provider,
          'usage' => usage&.to_h, 'truncated' => truncated, 'state_text' => state_text }.compact
      end
    end

    class Extraction
      # One field's answer.
      #
      # - +value+: the typed value, or nil when the input does not determine
      #   it. Estimates and forecasts carry their distribution in +raw+
      #   (+median+, +p10+, +p90+, +steps+ ...).
      # - +guess+: the best non-null candidate, for the types that return one
      #   (date, time, datetime, duration, compute), even when +value+ is nil.
      # - +confidence+: the model's probability for the returned value (for
      #   the guess, on typed answers).
      # - +span+: +[start, end]+ character offsets into the state, or nil.
      # - +raw+: the answer object exactly as the provider sent it.
      Answer = Data.define(:name, :type, :value, :guess, :confidence, :span, :raw) do
        def initialize(name:, type: nil, value: nil, guess: nil, confidence: nil, span: nil, raw: {}) # rubocop:disable Metrics/ParameterLists
          super(name: name.to_s, type: type&.to_s, value: value, guess: guess, confidence: confidence,
                span: span, raw: raw.freeze)
        end

        # @param hash [Hash] a provider answer object, or {#to_h}
        # @return [Answer]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          raw = hash.key?('raw') ? hash['raw'] : hash.except('name')
          new(name: hash['name'], type: hash['type'], value: hash['value'], guess: hash['guess'],
              confidence: hash['confidence'], span: hash['span'], raw: raw || {})
        end

        # @return [Boolean] whether the input determined a value
        def present? = !value.nil?

        # @return [Hash] string keys, nil fields left out
        def to_h
          { 'name' => name, 'type' => type, 'value' => value, 'guess' => guess, 'confidence' => confidence,
            'span' => span, 'raw' => raw }.compact
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
