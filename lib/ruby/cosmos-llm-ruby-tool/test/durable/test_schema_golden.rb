# frozen_string_literal: true

require 'test_helper'
require 'fileutils'

module Cosmos
  module Llm
    module Tool
      # One golden file per parameter form, holding the tool in each of the
      # three schema formats. Regenerate with COSMOS_UPDATE_GOLDEN=1 and read
      # the diff before committing it.
      class TestSchemaGolden < Minitest::Test
        GOLDEN_DIR = File.expand_path('../golden/schemas', __dir__)

        # A class tool whose schema is inferred from its keywords.
        class InferredGreetTool < Base
          tool_name 'greet'
          description 'Greets someone'

          def execute(name:, greeting: 'Hello') = "#{greeting}, #{name}!"
        end

        FORMS = {
          'scalars' => lambda {
            Definition.new(:scalars) do
              description 'Every scalar type'
              string :query, required: true, description: 'Search text'
              number :ratio, default: 0.5
              integer :limit, default: 10, description: 'Most results'
              boolean :exact
              string :sort, enum: %w[relevance date], default: 'relevance'
            end
          },
          'array_items' => lambda {
            Definition.new(:array_items) do
              description 'Arrays of scalars'
              parameter :tags, type: :array, items: :string, description: 'Labels'
              array :ids, of: :integer, required: true
              array :flags, of: { type: 'string', enum: %w[a b] }
            end
          },
          'array_of_objects' => lambda {
            Definition.new(:array_of_objects) do
              description 'An array of objects'
              array :people, required: true, description: 'Who to invite' do
                string :name, required: true
                integer :age
                array :emails, of: :string
              end
            end
          },
          'nested_object' => lambda {
            Definition.new(:nested_object) do
              description 'Nested objects'
              object :address, required: true do
                string :street, required: true
                string :city, required: true
                object :geo do
                  number :lat, required: true
                  number :lon, required: true
                end
              end
            end
          },
          'raw_properties' => lambda {
            Definition.new(:raw_properties) do
              description 'An object with raw JSON Schema properties'
              parameter :filter, type: :object,
                                 properties: { 'field' => { 'type' => 'string' }, 'value' => { type: 'number' } },
                                 required_properties: %w[field]
            end
          },
          'raw_schema' => lambda {
            Definition.new(:raw_schema) do
              description 'A raw JSON Schema for the whole input'
              parameters 'type' => 'object',
                         'properties' => {
                           'ids' => { 'type' => 'array', 'items' => { 'type' => 'integer' }, 'minItems' => 1 },
                           'mode' => { 'anyOf' => [{ 'type' => 'string' }, { 'type' => 'null' }] }
                         },
                         'required' => ['ids'],
                         'additionalProperties' => false
            end
          },
          'inferred' => -> { InferredGreetTool.new }
        }.freeze

        def formats(tool)
          json = ->(hash) { JSON.parse(JSON.generate(hash)) }
          { 'openai' => json[tool.to_openai_schema], 'anthropic' => json[tool.to_anthropic_schema],
            'json_schema' => json[tool.to_json_schema] }
        end

        FORMS.each do |form, build|
          define_method(:"test_#{form}_matches_its_golden_file") do
            path = File.join(GOLDEN_DIR, "#{form}.json")
            actual = formats(build.call)
            if ENV['COSMOS_UPDATE_GOLDEN']
              FileUtils.mkdir_p(GOLDEN_DIR)
              File.write(path, "#{JSON.pretty_generate(actual)}\n")
            end

            assert_equal JSON.parse(File.read(path)), actual, "#{form} drifted from #{path}"
          end

          define_method(:"test_#{form}_survives_the_spec_round_trip") do
            tool = build.call
            spec = Spec.from_h(JSON.parse(JSON.generate(tool.spec.to_h)))

            assert_equal tool.spec, spec
            assert_equal formats(tool), formats(spec)
          end
        end

        def test_every_format_carries_the_same_input_schema
          FORMS.each_value do |build|
            f = formats(build.call)
            assert_equal f['openai']['function']['parameters'], f['anthropic']['input_schema']
            assert_equal f['anthropic']['input_schema'], f['json_schema'].except('$schema', 'title', 'description')
          end
        end
      end
    end
  end
end
