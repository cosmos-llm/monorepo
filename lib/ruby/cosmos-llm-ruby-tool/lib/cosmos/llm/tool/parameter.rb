# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Tool
      # Represents a parameter definition for a tool.
      #
      # This class encapsulates parameter metadata including type, description,
      # validation rules, and default values. Arrays say what they hold with
      # +items:+ (or +of:+), and objects say what fields they have with a block
      # or +properties:+.
      #
      # @example Scalars
      #   Parameter.new(:name, type: :string, required: true)
      # @example An array of strings
      #   Parameter.new(:tags, type: :array, items: :string)
      # @example An object with fields
      #   Parameter.new(:address, type: :object) do
      #     string :street, required: true
      #     array :lines, of: :string
      #   end
      # @example An array of objects
      #   Parameter.new(:people, type: :array) { string :name, required: true }
      #
      # @see Definition
      # @see ParameterDSL
      class Parameter
        # @return [Symbol] The name of the parameter
        attr_reader :name

        # @return [Symbol] The type of the parameter
        attr_reader :type

        # @return [String] The description of the parameter
        attr_accessor :description

        # @return [Boolean] Whether the parameter is required
        attr_reader :required

        # @return [Array, nil] Allowed values for the parameter
        attr_reader :enum

        # @return [Object, nil] Default value for the parameter
        attr_reader :default

        # @return [Hash{String,Symbol => Parameter, Hash}] the fields of an
        #   object: nested parameters, or raw JSON Schemas
        attr_reader :properties

        # @return [Parameter, Hash, nil] what an array holds: a parameter
        #   (named +:items+), or a raw JSON Schema
        attr_reader :items

        # Valid parameter types
        VALID_TYPES = %i[string number integer boolean array object].freeze

        # Initializes a new Parameter.
        #
        # @param name [Symbol, String] The parameter name
        # @param type [Symbol] The parameter type
        # @param description [String] Parameter description
        # @param required [Boolean] Whether the parameter is required
        # @param enum [Array] Allowed values
        # @param default [Object] Default value
        # @param properties [Hash] the fields of an object: name to {Parameter}
        #   or to a raw JSON Schema hash
        # @param items [Symbol, Hash, Parameter, nil] what an array holds: a
        #   type name, a raw JSON Schema, or a {Parameter}
        # @param of [Symbol, Hash, Parameter, nil] same as +items:+
        # @param required_properties [Array<String, Symbol>] fields that are
        #   required, besides nested parameters declared +required: true+
        # @yield nested fields in the {ParameterDSL}: an object's
        #   properties, or the fields of an array's object items
        # @return [Parameter] A new parameter instance
        # @raise [ArgumentError] If the type is invalid
        def initialize(name, type: :string, description: '', required: false, enum: nil, default: nil,
                       properties: nil, items: nil, of: nil, required_properties: nil, &block)
          raise ArgumentError, 'Parameter name cannot be nil' if name.nil?

          @name = name.to_s.to_sym
          @type = type.to_sym
          @description = description || ''
          @required = required ? true : false
          @enum = enum
          @default = default
          @properties = properties || {}
          @required_properties = Array(required_properties).map(&:to_s)

          validate_inputs!
          validate_type!
          @items = coerce_items(items || of)
          nest(&block) if block
        end

        # Checks if the parameter is required.
        #
        # @return [Boolean] True if required
        def required?
          @required
        end

        # Checks if the parameter has enum values.
        #
        # @return [Boolean] True if enum is defined
        def enum?
          !@enum.nil? && !@enum.empty?
        end

        # Whether the parameter describes what it contains (array items or
        # object properties).
        #
        # @return [Boolean]
        def nested?
          !@items.nil? || !@properties.empty?
        end

        # Names of the object fields that are required.
        #
        # @return [Array<String>]
        def required_properties
          nested = @properties.filter_map { |key, value| key.to_s if value.is_a?(Parameter) && value.required? }
          (nested + @required_properties).uniq
        end

        # Validates a value against this parameter's specification, including
        # nested items and properties.
        #
        # @param value [Object] The value to validate
        # @return [Boolean] True if valid
        # @raise [ValidationError] If validation fails
        def validate(value)
          # Check required
          raise ValidationError, "Parameter '#{@name}' is required" if required? && value.nil?

          return true if value.nil? # Optional parameter not provided

          # Check type
          unless valid_type?(value)
            raise ValidationError, "Parameter '#{@name}' must be of type #{@type}, got #{value.class}"
          end

          # Check enum
          if enum? && !@enum.include?(value)
            raise ValidationError, "Parameter '#{@name}' must be one of #{@enum.inspect}, got #{value.inspect}"
          end

          validate_nested!(value) if nested?
          true
        end

        # The JSON Schema of this parameter: symbol keys, property names as
        # strings. This is the one lowering every schema format uses.
        #
        # @return [Hash]
        def schema
          schema = { type: @type.to_s }
          schema[:description] = @description unless @description.to_s.empty?
          schema[:enum] = @enum if enum?
          schema[:default] = @default unless @default.nil?
          schema[:items] = @items.is_a?(Parameter) ? @items.schema : Schemas.symbolize(@items) if @items
          unless @properties.empty?
            schema[:properties] = @properties.to_h do |key, value|
              [key.to_s, value.is_a?(Parameter) ? value.schema : Schemas.symbolize(value)]
            end
            required = required_properties
            schema[:required] = required unless required.empty?
          end
          schema
        end

        # Converts the parameter to a hash representation.
        #
        # @return [Hash] Hash with parameter metadata
        def to_h
          {
            name: @name,
            type: @type,
            description: @description,
            required: @required,
            enum: @enum,
            default: @default,
            items: @items.is_a?(Parameter) ? @items.to_h : @items,
            properties: @properties.transform_values { |v| v.is_a?(Parameter) ? v.to_h : v }
          }.compact
        end

        # The IR shape: the Rust +ParameterDef+ serde shape (+name+,
        # +param_type+, +description+, +required+, +enum_values+, +default+),
        # plus +items+, +properties+ and +required_properties+ as JSON Schema
        # when the parameter has them (Rust has no nested parameters yet).
        #
        # @return [Hash] string keys
        def to_spec_h
          hash = { 'name' => @name.to_s, 'param_type' => @type.to_s, 'description' => @description.to_s,
                   'required' => @required, 'enum_values' => json(@enum), 'default' => json(@default) }
          full = schema
          hash['items'] = json(full[:items]) if full[:items]
          if full[:properties]
            hash['properties'] = json(full[:properties])
            hash['required_properties'] = full[:required] if full[:required]
          end
          hash
        end

        # Reads {#to_spec_h} back, or the Rust +ParameterDef+ shape.
        #
        # @param hash [Hash] string or symbol keys
        # @return [Parameter]
        def self.from_spec_h(hash)
          get = ->(key) { hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym] }
          new(get[:name], type: get[:param_type] || get[:type] || :string, description: get[:description].to_s,
                          required: get[:required], enum: get[:enum_values] || get[:enum], default: get[:default],
                          items: get[:items], properties: get[:properties],
                          required_properties: get[:required_properties])
        end

        # Parameters are equal when their IR shapes are.
        #
        # @return [Boolean]
        def ==(other)
          other.is_a?(Parameter) && to_spec_h == other.to_spec_h
        end
        alias eql? ==

        # @return [Integer]
        def hash = to_spec_h.hash

        private

        # Validates the input parameters.
        #
        # @raise [ArgumentError] If inputs are invalid
        # @return [void]
        def validate_inputs!
          raise ArgumentError, 'enum must be an Array or nil' if @enum && !@enum.is_a?(Array)
          raise ArgumentError, 'properties must be a Hash or nil' if @properties && !@properties.is_a?(Hash)
        end

        # Validates that the type is valid.
        #
        # @raise [ArgumentError] If type is invalid
        # @return [void]
        def validate_type!
          return if VALID_TYPES.include?(@type)

          raise ArgumentError, "Invalid parameter type: #{@type}. Must be one of #{VALID_TYPES.inspect}"
        end

        # @return [Parameter, Hash, nil]
        def coerce_items(items)
          return nil if items.nil?
          raise ArgumentError, "items: only applies to arrays, not #{@type}" unless @type == :array

          case items
          when Parameter, Hash then items
          when Symbol, String then Parameter.new(:items, type: items)
          else raise ArgumentError, "items must be a type name, a JSON Schema Hash or a Parameter, got #{items.class}"
          end
        end

        # Builds the nested fields a block declares.
        #
        # @return [void]
        def nest(&)
          fields = ParameterSet.build(&)
          case @type
          when :object
            fields.each { |param| @properties[param.name.to_s] = param }
          when :array
            raise ArgumentError, "array '#{@name}' takes items: or a block, not both" if @items

            @items = Parameter.new(:items, type: :object, properties: fields.to_h { |p| [p.name.to_s, p] })
          else
            raise ArgumentError, "a block only applies to object and array parameters, not #{@type}"
          end
        end

        # @raise [ValidationError]
        def validate_nested!(value)
          problems = SchemaCheck.errors(JSON.parse(JSON.generate(schema)), value, @name.to_s)
          return if problems.empty?

          raise ValidationError, "Parameter '#{@name}' is invalid: #{problems.join('; ')}"
        end

        # A JSON copy (string keys), or nil.
        def json(value)
          value.nil? ? nil : JSON.parse(JSON.generate(value))
        end

        # Checks if a value matches the parameter type.
        #
        # @param value [Object] The value to check
        # @return [Boolean] True if the value matches the type
        def valid_type?(value)
          case @type
          when :string
            value.is_a?(String)
          when :number
            value.is_a?(Numeric)
          when :integer
            value.is_a?(Integer)
          when :boolean
            value.is_a?(TrueClass) || value.is_a?(FalseClass)
          when :array
            value.is_a?(Array)
          when :object
            value.is_a?(Hash)
          else
            false
          end
        end
      end

      # Declares parameters: +parameter+ and one helper per type. Mixed into
      # {Definition} (the block DSL), {Base} (class macros) and nested
      # object/array blocks.
      #
      # @example
      #   string  :city, required: true, description: 'City name'
      #   integer :days, default: 3
      #   array   :tags, of: :string
      #   object  :origin do
      #     number :lat, required: true
      #     number :lon, required: true
      #   end
      #   array :stops do        # an array of objects
      #     string :name, required: true
      #   end
      module ParameterDSL
        # Adds a parameter.
        #
        # @param name [Symbol, String]
        # @param options [Hash] see {Parameter#initialize}
        # @return [Parameter]
        def parameter(name, **, &)
          add_parameter(Parameter.new(name, **, &))
        end

        # @!method string(name, **options)
        #   @return [Parameter] a +:string+ parameter
        # @!method number(name, **options)
        #   @return [Parameter] a +:number+ parameter
        # @!method integer(name, **options)
        #   @return [Parameter] an +:integer+ parameter
        # @!method boolean(name, **options)
        #   @return [Parameter] a +:boolean+ parameter
        %i[string number integer boolean].each do |type|
          define_method(type) { |name, **options| parameter(name, **options, type: type) }
        end

        # An array parameter. +of:+ names what it holds (a type, a JSON
        # Schema or a {Parameter}); a block declares object items instead.
        #
        # @return [Parameter]
        def array(name, of: nil, **, &)
          parameter(name, **, type: :array, items: of, &)
        end

        # An object parameter; the block declares its fields.
        #
        # @return [Parameter]
        def object(name, **, &)
          parameter(name, **, type: :object, &)
        end
      end

      # The fields a nested block declares.
      # @api private
      class ParameterSet
        include ParameterDSL

        # @return [Array<Parameter>]
        def self.build(&)
          set = new
          set.instance_eval(&)
          set.fields
        end

        # @return [Array<Parameter>]
        attr_reader :fields

        def initialize
          @fields = []
        end

        # @return [Parameter]
        def add_parameter(param)
          @fields << param
          param
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
