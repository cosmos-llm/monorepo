# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      # Namespace for schema generators.
      #
      # This module contains schema generators for different LLM providers,
      # converting tool definitions into provider-specific formats. All three
      # wrap one lowering, {Schemas.input_schema}, so a parameter reads the
      # same in every format (as in the Rust +schemas.rs+).
      #
      # Generated schemas use symbol keys for JSON Schema keywords and string
      # keys for property names.
      module Schemas
        # Keywords whose value maps names to schemas, so the names stay
        # strings when a raw schema is normalized.
        NAME_MAPS = %w[properties patternProperties $defs definitions dependentSchemas].freeze

        # Keywords whose value is data, not schema, and is left as given.
        DATA_KEYWORDS = %w[enum const default examples required].freeze

        # The object schema a tool's input must match: the raw schema given
        # with +parameters(hash)+, else one built from the parameters.
        #
        # @param tool [Definition, Spec]
        # @return [Hash]
        def self.input_schema(tool)
          raw = tool.input_schema
          return symbolize(raw) if raw

          properties = {}
          required = []
          tool.parameters.each do |param|
            properties[param.name.to_s] = param.schema
            required << param.name.to_s if param.required?
          end

          result = { type: 'object', properties: properties }
          result[:required] = required unless required.empty?
          result
        end

        # A raw JSON Schema in the generated convention: keyword keys as
        # symbols, property names as strings, data values left alone.
        #
        # @param schema [Object]
        # @return [Object]
        def self.symbolize(schema)
          case schema
          when Hash
            schema.to_h do |key, value|
              name = key.to_s
              converted =
                if NAME_MAPS.include?(name) && value.is_a?(Hash)
                  value.to_h { |k, v| [k.to_s, symbolize(v)] }
                elsif DATA_KEYWORDS.include?(name)
                  value
                else
                  symbolize(value)
                end
              [name.to_sym, converted]
            end
          when Array then schema.map { |item| symbolize(item) }
          else schema
          end
        end

        # Converts a parameter type to its JSON Schema type.
        #
        # @param type [Symbol] The parameter type
        # @return [String] The JSON schema type
        # @raise [ArgumentError] If type is unknown
        def self.json_schema_type(type)
          raise ArgumentError, "Unknown parameter type: #{type}" unless Parameter::VALID_TYPES.include?(type)

          type.to_s
        end

        # OpenAI function schema generator.
        #
        # Generates schemas compatible with OpenAI's function calling API.
        module OpenAi
          # Generates an OpenAI function schema from a tool definition.
          #
          # @param tool [Definition, Spec] The tool to generate schema for
          # @return [Hash] The OpenAI function schema
          def self.generate(tool)
            {
              type: 'function',
              function: {
                name: tool.name.to_s,
                description: tool.description,
                parameters: generate_parameters(tool)
              }
            }
          end

          # Generates the parameters section of the schema.
          #
          # @param tool [Definition, Spec] The tool definition
          # @return [Hash] The parameters schema
          def self.generate_parameters(tool) = Schemas.input_schema(tool)

          # Generates schema for a single parameter.
          #
          # @param param [Parameter] The parameter
          # @return [Hash] The parameter schema
          def self.parameter_schema(param) = param.schema

          # @see Schemas.json_schema_type
          def self.json_schema_type(type) = Schemas.json_schema_type(type)
        end

        # Anthropic tool schema generator.
        #
        # Generates schemas compatible with Anthropic Claude's tool use API.
        module Anthropic
          # Generates an Anthropic tool schema from a tool definition.
          #
          # @param tool [Definition, Spec] The tool to generate schema for
          # @return [Hash] The Anthropic tool schema
          def self.generate(tool)
            {
              name: tool.name.to_s,
              description: tool.description,
              input_schema: generate_input_schema(tool)
            }
          end

          # Generates the input schema section.
          #
          # @param tool [Definition, Spec] The tool definition
          # @return [Hash] The input schema
          def self.generate_input_schema(tool) = Schemas.input_schema(tool)

          # Generates schema for a single parameter.
          #
          # @param param [Parameter] The parameter
          # @return [Hash] The parameter schema
          def self.parameter_schema(param) = param.schema

          # @see Schemas.json_schema_type
          def self.json_schema_type(type) = Schemas.json_schema_type(type)
        end

        # Generic JSON Schema generator.
        #
        # Generates standard JSON Schema for tools.
        module JsonSchema
          # Generates a JSON Schema from a tool definition.
          #
          # @param tool [Definition, Spec] The tool to generate schema for
          # @return [Hash] The JSON Schema
          def self.generate(tool)
            {
              '$schema': 'http://json-schema.org/draft-07/schema#',
              title: tool.name.to_s,
              description: tool.description
            }.merge(Schemas.input_schema(tool))
          end

          # Generates schema for a single parameter.
          #
          # @param param [Parameter] The parameter
          # @return [Hash] The parameter schema
          def self.parameter_schema(param) = param.schema

          # @see Schemas.json_schema_type
          def self.json_schema_type(type) = Schemas.json_schema_type(type)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
