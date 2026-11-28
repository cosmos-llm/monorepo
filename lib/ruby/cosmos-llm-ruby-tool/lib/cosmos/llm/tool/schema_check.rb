# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      # Checks a value against the part of JSON Schema that tool schemas use:
      # +type+ (a name or a list), +enum+, +const+, +items+, +properties+,
      # +required+, +additionalProperties: false+, +minItems+/+maxItems+ and
      # +anyOf+/+oneOf+ (passes when any branch does).
      #
      # Anything else (+pattern+, +format+, +$ref+, ...) is not checked. This is
      # a guard against the usual model mistakes (a missing field, a string
      # where a number belongs) before a tool runs, not a full validator.
      #
      # Schemas may use string or symbol keys, and so may values.
      #
      # @example
      #   schema = { type: 'object', properties: { 'n' => { type: 'integer' } }, required: ['n'] }
      #   SchemaCheck.errors(schema, { 'n' => 'x' }) # => ["n: must be of type integer, got String"]
      module SchemaCheck
        # JSON Schema type names and the Ruby values that satisfy them.
        TYPES = {
          'string' => ->(v) { v.is_a?(String) },
          'number' => ->(v) { v.is_a?(Numeric) },
          'integer' => ->(v) { v.is_a?(Integer) },
          'boolean' => ->(v) { [true, false].include?(v) },
          'array' => ->(v) { v.is_a?(Array) },
          'object' => ->(v) { v.is_a?(Hash) },
          'null' => lambda(&:nil?)
        }.freeze

        # @param schema [Hash] a JSON Schema
        # @param value [Object] the value to check
        # @param path [String] where +value+ sits, for messages
        # @return [Array<String>] one message per problem, empty when valid
        def self.errors(schema, value, path = '')
          return [] unless schema.is_a?(Hash)

          problems = []
          type_errors = check_type(schema, value, path)
          return type_errors unless type_errors.empty?

          problems.concat(check_enum(schema, value, path))
          problems.concat(check_any_of(schema, value, path))
          case value
          when Hash then problems.concat(check_object(schema, value, path))
          when Array then problems.concat(check_array(schema, value, path))
          end
          problems
        end

        # @return [Boolean] whether +value+ satisfies +schema+
        def self.valid?(schema, value) = errors(schema, value).empty?

        # @api private
        def self.get(hash, key)
          return nil unless hash.is_a?(Hash)

          hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym]
        end

        # @api private
        def self.key?(hash, key) = hash.key?(key.to_s) || hash.key?(key.to_sym)

        # @api private
        def self.label(path) = path.empty? ? 'value' : path

        # @api private
        def self.check_type(schema, value, path)
          types = Array(get(schema, :type)).map(&:to_s)
          return [] if types.empty?
          return [] if types.any? { |t| TYPES.fetch(t, ->(_) { true }).call(value) }

          ["#{label(path)}: must be of type #{types.join(' or ')}, got #{value.class}"]
        end

        # @api private
        def self.check_enum(schema, value, path)
          problems = []
          allowed = get(schema, :enum)
          if allowed.is_a?(Array) && !allowed.include?(value)
            problems << "#{label(path)}: must be one of #{allowed.inspect}, got #{value.inspect}"
          end
          if key?(schema, :const) && get(schema, :const) != value
            problems << "#{label(path)}: must be #{get(schema, :const).inspect}"
          end
          problems
        end

        # @api private
        def self.check_any_of(schema, value, path)
          branches = get(schema, :anyOf) || get(schema, :oneOf)
          return [] unless branches.is_a?(Array) && !branches.empty?
          return [] if branches.any? { |branch| errors(branch, value, path).empty? }

          ["#{label(path)}: matches none of the allowed schemas"]
        end

        # @api private
        def self.check_object(schema, value, path)
          properties = get(schema, :properties) || {}
          problems = Array(get(schema, :required)).filter_map do |name|
            "#{join(path, name)}: is required" if field(value, name).nil?
          end
          properties.each do |name, sub|
            next unless key?(value, name)

            problems.concat(errors(sub, field(value, name), join(path, name)))
          end
          if get(schema, :additionalProperties) == false
            known = properties.keys.map(&:to_s)
            value.each_key do |k|
              problems << "#{join(path, k)}: is not a known property" unless known.include?(k.to_s)
            end
          end
          problems
        end

        # @api private
        def self.check_array(schema, value, path)
          problems = []
          min = get(schema, :minItems)
          max = get(schema, :maxItems)
          problems << "#{label(path)}: needs at least #{min} items" if min && value.size < min
          problems << "#{label(path)}: allows at most #{max} items" if max && value.size > max
          items = get(schema, :items)
          return problems unless items.is_a?(Hash)

          value.each_with_index { |item, i| problems.concat(errors(items, item, "#{path}[#{i}]")) }
          problems
        end

        # @api private
        def self.field(hash, name)
          hash.key?(name.to_s) ? hash[name.to_s] : hash[name.to_s.to_sym]
        end

        # @api private
        def self.join(path, name) = path.empty? ? name.to_s : "#{path}.#{name}"

        private_class_method :get, :key?, :label, :check_type, :check_enum, :check_any_of,
                             :check_object, :check_array, :field, :join
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
