# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Tool
      # The data half of a tool: what providers, policies and session logs
      # see. Mirrors the Rust +ToolSpec+ (+cosmos-llm-rust-tool/src/spec.rs+);
      # a {Definition} is a Spec plus the handler, the per-call effect block
      # and the +rescue_from+ handlers, none of which can be data.
      #
      # +to_h+ writes the Rust serde shape (+name+, +description+,
      # +parameters+ as +ParameterDef+ hashes, +timeout_ms+, +effect+,
      # +idempotent+, +billable+; the optional ones only when set), plus
      # +input_schema+ when the tool was given a raw JSON Schema, and the
      # Ruby-only +exclusive+ (the Rust reader ignores it) when set. The Ruby
      # gem has no +hints+ or +output_limit+ yet, so it writes neither and
      # ignores both on read.
      #
      # @example
      #   spec = Tool.define(:search, register: false) { string :q, required: true }.spec
      #   Spec.from_h(JSON.parse(JSON.generate(spec.to_h))) == spec # => true
      #   spec.to_anthropic_schema[:input_schema][:required]      # => ["q"]
      Spec = Data.define(:name, :description, :parameters, :input_schema, :effect, :timeout_ms,
                         :idempotent, :billable, :exclusive) do
        def initialize(name:, description: '', parameters: [], input_schema: nil, effect: nil, timeout_ms: nil,
                       idempotent: false, billable: false, exclusive: false)
          super(name: name.to_s.to_sym, description: description.to_s, parameters: Array(parameters).freeze,
                input_schema: input_schema && JSON.parse(JSON.generate(input_schema)).freeze,
                effect: effect.nil? ? nil : Tool.effect(effect), timeout_ms: timeout_ms&.to_i,
                idempotent: idempotent ? true : false, billable: billable ? true : false,
                exclusive: exclusive ? true : false)
        end

        # Reads the Rust serde shape (or {#to_h}).
        #
        # @param hash [Hash] string or symbol keys
        # @return [Spec]
        def self.from_h(hash)
          get = ->(key) { hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym] }
          new(name: get[:name], description: get[:description].to_s,
              parameters: Array(get[:parameters]).map { |p| Parameter.from_spec_h(p) },
              input_schema: get[:input_schema], effect: get[:effect], timeout_ms: get[:timeout_ms],
              idempotent: get[:idempotent], billable: get[:billable], exclusive: get[:exclusive])
        end

        # The effect of a call before its input is known: {#effect}, else
        # +:unknown+.
        #
        # @return [Symbol]
        def static_effect = effect || :unknown

        # @return [Float, nil] the timeout in seconds
        def timeout = timeout_ms && (timeout_ms / 1000.0)

        # @return [Hash] the OpenAI function schema
        def to_openai_schema = Schemas::OpenAi.generate(self)

        # @return [Hash] the Anthropic tool schema
        def to_anthropic_schema = Schemas::Anthropic.generate(self)

        # @return [Hash] a JSON Schema
        def to_json_schema = Schemas::JsonSchema.generate(self)

        # @return [Hash] string keys
        def to_h
          hash = { 'name' => name.to_s, 'description' => description, 'parameters' => parameters.map(&:to_spec_h) }
          hash['input_schema'] = input_schema if input_schema
          hash['timeout_ms'] = timeout_ms if timeout_ms
          hash['effect'] = effect.to_s if effect
          hash['idempotent'] = true if idempotent
          hash['billable'] = true if billable
          hash['exclusive'] = true if exclusive
          hash
        end

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
