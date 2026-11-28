# frozen_string_literal: true

module Cosmos
  module Llm
    module HumanInput
      # The part of JSON Schema an answer is checked against.
      #
      # @api private
      module AnswerCheck
        TYPES = { 'string' => [String], 'boolean' => [TrueClass, FalseClass], 'integer' => [Integer],
                  'number' => [Numeric], 'object' => [Hash], 'array' => [Array], 'null' => [NilClass] }.freeze

        module_function

        # @return [String, nil] what is wrong with +value+, or nil
        def problem(schema, value)
          return nil unless schema.is_a?(Hash)

          type_problem(schema, value) || enum_problem(schema, value) || required_problem(schema, value)
        end

        def type_problem(schema, value)
          types = Array(schema['type'])
          "expected #{types.join(' or ')}" unless types.empty? || types.any? { |t| of_type?(t, value) }
        end

        def enum_problem(schema, value)
          enum = schema['enum']
          "#{value.inspect} is not one of #{enum.join(', ')}" if enum && !enum.include?(value)
        end

        def required_problem(schema, value)
          missing = value.is_a?(Hash) ? Array(schema['required']) - value.keys : []
          "missing #{missing.join(', ')}" unless missing.empty?
        end

        def of_type?(type, value)
          return value.is_a?(Integer) || (value.is_a?(Float) && value == value.floor) if type == 'integer'

          TYPES.fetch(type, [Object]).any? { |klass| value.is_a?(klass) }
        end
      end
    end
  end
end
