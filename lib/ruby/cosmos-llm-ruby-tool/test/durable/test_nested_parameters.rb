# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module Tool
      # Array items, nested objects, raw schemas and the checks on them.
      class TestNestedParameters < Minitest::Test
        def invite_tool
          Definition.new(:invite) do
            array :people, required: true do
              string :name, required: true
              array :emails, of: :string
            end
            object :venue do
              string :city, required: true
            end
            execute { |params| params }
          end
        end

        def test_items_accepts_a_type_a_schema_or_a_parameter
          by_type = Parameter.new(:a, type: :array, items: :string)
          by_schema = Parameter.new(:a, type: :array, items: { 'type' => 'string' })
          by_param = Parameter.new(:a, type: :array, of: Parameter.new(:items, type: :string))

          assert_equal({ type: 'array', items: { type: 'string' } }, by_type.schema)
          assert_equal by_type.schema, by_schema.schema
          assert_equal by_type.schema, by_param.schema
        end

        def test_items_on_a_non_array_is_an_error
          assert_raises(ArgumentError) { Parameter.new(:a, type: :string, items: :string) }
          assert_raises(ArgumentError) { Parameter.new(:a, type: :string) { string :b } }
          assert_raises(ArgumentError) { Parameter.new(:a, type: :array, items: 42) }
        end

        def test_a_valid_nested_input_passes
          input = { 'people' => [{ 'name' => 'Ada', 'emails' => ['ada@example.com'] }],
                    'venue' => { 'city' => 'London' } }

          assert_equal input.transform_keys(&:to_sym), invite_tool.call(input)
        end

        def test_nested_problems_name_their_path
          error = assert_raises(ValidationError) do
            invite_tool.call('people' => [{ 'name' => 'Ada' }, { 'emails' => [1] }])
          end

          assert_includes error.message, "Parameter 'people' is invalid"
          assert_includes error.message, 'people[1].name: is required'
          assert_includes error.message, 'people[1].emails[0]: must be of type string, got Integer'
        end

        def test_a_nested_object_checks_its_required_fields
          error = assert_raises(ValidationError) { invite_tool.call('people' => [], 'venue' => {}) }

          assert_includes error.message, 'venue.city: is required'
        end

        def test_symbol_keyed_nested_input_is_accepted
          result = invite_tool.call(people: [{ name: 'Ada' }])

          assert_equal [{ name: 'Ada' }], result[:people]
        end

        def test_raw_schema_validates_and_keeps_every_field
          tool = Definition.new(:raw) do
            parameters type: 'object',
                       properties: { 'ids' => { type: 'array', items: { type: 'integer' } },
                                     'mode' => { type: 'string', default: 'fast' } },
                       required: ['ids']
            execute { |params| params }
          end

          assert_equal [], tool.parameters
          assert_equal({ ids: [1], mode: 'fast', extra: true }, tool.call('ids' => [1], 'extra' => true))
          error = assert_raises(ValidationError) { tool.call('ids' => ['x']) }
          assert_equal 'ids[0]: must be of type integer, got String', error.message
          assert_raises(ValidationError) { tool.call({}) }
        end

        def test_parameters_block_evaluates_the_helpers
          tool = Definition.new(:blocky) do
            parameters do
              string :q, required: true
              integer :n
            end
          end

          assert_equal %i[q n], tool.parameters.map(&:name)
        end

        def test_raw_schema_must_be_a_hash
          assert_raises(ArgumentError) { Definition.new(:bad) { parameters 'nope' } }
        end

        def test_parameter_ir_mirrors_the_rust_parameter_def
          param = Parameter.new(:limit, type: :integer, description: 'Most', required: true, default: 10)

          assert_equal({ 'name' => 'limit', 'param_type' => 'integer', 'description' => 'Most', 'required' => true,
                         'enum_values' => nil, 'default' => 10 }, param.to_spec_h)
          assert_equal param, Parameter.from_spec_h(param.to_spec_h)
        end

        def test_nested_parameter_ir_carries_items_and_properties_as_json_schema
          people = invite_tool.parameters.first
          hash = people.to_spec_h

          assert_equal 'object', hash.dig('items', 'type')
          assert_equal ['name'], hash.dig('items', 'required')
          back = Parameter.from_spec_h(JSON.parse(JSON.generate(hash)))
          assert_equal people.schema, back.schema
          assert_raises(ValidationError) { back.validate([{ 'emails' => [] }]) }
        end
      end

      # The schema checker on its own.
      class TestSchemaCheck < Minitest::Test
        def test_types_enum_and_const
          assert_empty SchemaCheck.errors({ 'type' => %w[string null] }, nil)
          assert_equal ['value: must be of type integer, got Float'], SchemaCheck.errors({ type: 'integer' }, 1.5)
          assert_equal ['value: must be one of ["a"], got "b"'], SchemaCheck.errors({ enum: ['a'] }, 'b')
          assert_equal ['value: must be 1'], SchemaCheck.errors({ const: 1 }, 2)
        end

        def test_arrays_and_objects
          schema = { 'type' => 'object', 'additionalProperties' => false, 'required' => ['xs'],
                     'properties' => { 'xs' => { 'type' => 'array', 'minItems' => 1, 'maxItems' => 2 } } }

          assert_empty SchemaCheck.errors(schema, { 'xs' => [1] })
          assert_equal ['xs: needs at least 1 items'], SchemaCheck.errors(schema, { 'xs' => [] })
          assert_equal ['xs: allows at most 2 items'], SchemaCheck.errors(schema, { 'xs' => [1, 2, 3] })
          assert_equal ['xs: is required', 'y: is not a known property'], SchemaCheck.errors(schema, { 'y' => 1 })
        end

        def test_any_of_passes_when_a_branch_does
          schema = { anyOf: [{ type: 'string' }, { type: 'integer' }] }

          assert SchemaCheck.valid?(schema, 3)
          refute SchemaCheck.valid?(schema, 3.5)
        end

        def test_unchecked_keywords_and_non_hash_schemas_pass
          assert_empty SchemaCheck.errors({ 'pattern' => '^a' }, 'zzz')
          assert_empty SchemaCheck.errors(true, 'anything')
        end
      end
    end
  end
end
