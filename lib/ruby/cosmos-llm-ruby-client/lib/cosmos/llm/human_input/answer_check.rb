# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module HumanInput
      # The part of JSON Schema an answer is checked against, as the Rust
      # +human_input::validate_answer+: +type+ (one or a list), +enum+,
      # +const+, an object's +required+ and +properties+, and an array's
      # +items+. Other keywords are ignored. Messages name where the
      # mismatch is (+$+, +$.name+, +$[1]+) and read as the Rust ones.
      #
      # @api private
      module AnswerCheck
        module_function

        # @param schema [Object] nil or +{}+ accepts anything
        # @param value [Object] JSON data (string keys)
        # @return [String, nil] what is wrong with +value+, or nil
        def problem(schema, value, at = '$')
          return nil unless schema.is_a?(Hash)

          type_problem(schema, value, at) || enum_problem(schema, value, at) || const_problem(schema, value, at) ||
            object_problem(schema, value, at) || items_problem(schema, value, at)
        end

        def type_problem(schema, value, at)
          types = Array(schema['type']).grep(String)
          return nil if types.empty? || types.any? { |t| of_type?(t, value) }

          "#{at}: expected #{types.join(' or ')}, got #{type_name(value)}"
        end

        def enum_problem(schema, value, at)
          enum = schema['enum']
          return nil unless enum.is_a?(Array) && !enum.include?(value)

          "#{at}: must be one of #{enum.map { |v| JSON.generate(v) }.join(', ')}"
        end

        def const_problem(schema, value, at)
          "#{at}: must be #{JSON.generate(schema['const'])}" if schema.key?('const') && schema['const'] != value
        end

        def object_problem(schema, value, at)
          return nil unless value.is_a?(Hash)

          missing = Array(schema['required']).grep(String).find { |name| !value.key?(name) }
          return "#{at}: missing required field #{JSON.generate(missing)}" if missing

          properties_problem(schema['properties'], value, at)
        end

        def properties_problem(props, value, at)
          return nil unless props.is_a?(Hash)

          props.each do |name, sub|
            found = value.key?(name) ? problem(sub, value[name], "#{at}.#{name}") : nil
            return found if found
          end
          nil
        end

        def items_problem(schema, value, at)
          return nil unless value.is_a?(Array) && schema.key?('items')

          value.each_with_index do |item, i|
            found = problem(schema['items'], item, "#{at}[#{i}]")
            return found if found
          end
          nil
        end

        TYPES = { 'null' => [NilClass], 'boolean' => [TrueClass, FalseClass], 'string' => [String],
                  'number' => [Numeric], 'integer' => [Integer], 'array' => [Array], 'object' => [Hash] }.freeze

        def of_type?(type, value) = TYPES.fetch(type, [BasicObject]).any? { |klass| value.is_a?(klass) }

        def type_name(value)
          case value
          when nil then 'null'
          when true, false then 'boolean'
          when Integer then 'integer'
          when Numeric then 'number'
          when String then 'string'
          when Array then 'array'
          else 'object'
          end
        end
      end
    end
  end
end
