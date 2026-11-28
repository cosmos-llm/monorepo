# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module Tool
      # Class-based tools.
      class TestBase < Minitest::Test
        # Declared parameters, metadata macros and a rescue handler.
        class WeatherLookupTool < Base
          description 'Current weather'
          effect :read_only
          idempotent
          timeout 5
          string :city, required: true, description: 'City name'
          string :units, enum: %w[c f], default: 'c'

          rescue_from KeyError, with: :unknown_city

          CITIES = { 'Oslo' => 4 }.freeze

          def execute(city:, units:)
            temp = CITIES.fetch(city)
            "#{city}: #{temp}#{units}"
          end

          private

          def unknown_city(error) = { error: "unknown city (#{error.message})" }
        end

        # Schema inferred from keywords; receives the call.
        class Greet < Base
          description 'Greets'

          def execute(name:, greeting: 'Hello', tool_call: nil)
            [greeting, name, tool_call&.id].compact.join(' ')
          end
        end

        # Takes the input as one Hash.
        class Echo < Base
          tool_name :echo_hash
          namespace 'util'
          parameters type: 'object', properties: { 'x' => { type: 'integer' } }

          def execute(params) = params
        end

        # Inherits everything, changes the description.
        class ColdWeather < WeatherLookupTool
          description 'Cold weather'
        end

        def test_name_comes_from_the_class_without_a_tool_suffix
          assert_equal :weather_lookup, WeatherLookupTool.new.name
          assert_equal 'weather_lookup', WeatherLookupTool.tool_name
          assert_equal :greet, Greet.new.name
        end

        def test_tool_name_and_namespace
          assert_equal :util_echo_hash, Echo.new.name
          assert_equal 'util_echo_hash', Echo.to_anthropic_schema[:name]
        end

        def test_an_anonymous_class_needs_a_tool_name
          assert_raises(ArgumentError) { Class.new(Base).new }
          assert_equal :anon, Class.new(Base) { tool_name 'anon' }.new.name
        end

        def test_an_instance_is_a_definition_with_the_class_settings
          tool = WeatherLookupTool.new
          spec = tool.spec

          assert_kind_of Definition, tool
          assert_equal 'Current weather', spec.description
          assert_equal :read_only, spec.effect
          assert_equal :read_only, tool.call_effect({})
          assert spec.idempotent
          refute spec.billable
          assert_equal 5000, spec.timeout_ms
          assert_equal %i[city units], spec.parameters.map(&:name)
        end

        def test_execute_gets_keywords_with_defaults_applied
          assert_equal 'Oslo: 4c', WeatherLookupTool.call(city: 'Oslo')
          assert_equal 'Oslo: 4f', WeatherLookupTool.new.call('city' => 'Oslo', 'units' => 'f', 'stray' => 1)
        end

        def test_bad_input_raises_from_call_and_is_an_error_outcome
          assert_raises(ValidationError) { WeatherLookupTool.call(units: 'c') }

          outcome = WeatherLookupTool.call_outcome({ 'units' => 'k', 'city' => 'Oslo' })
          assert outcome.is_error
          assert_match(/Invalid tool arguments: Parameter 'units' must be one of/, JSON.parse(outcome.text)['error'])
        end

        def test_rescue_from_method_shapes_the_error
          assert_equal({ error: 'unknown city (key not found: "Paris")' }, WeatherLookupTool.call(city: 'Paris'))

          outcome = WeatherLookupTool.call_outcome({ 'city' => 'Paris' })
          assert outcome.is_error
          assert_equal({ 'error' => 'unknown city (key not found: "Paris")' }, JSON.parse(outcome.text))
        end

        def test_subclasses_inherit_and_override
          spec = ColdWeather.spec

          assert_equal :cold_weather, spec.name
          assert_equal 'Cold weather', spec.description
          assert_equal %i[city units], spec.parameters.map(&:name)
          assert ColdWeather.call_outcome({ 'city' => 'Rome' }).is_error
          assert_equal 'Current weather', WeatherLookupTool.description
        end

        def test_inferred_schema_matches_the_explicit_dsl
          explicit = Definition.new(:greet) do
            description 'Greets'
            string :name, required: true
            string :greeting
          end

          assert_equal explicit.to_anthropic_schema, Greet.to_anthropic_schema
          assert_equal explicit.to_openai_schema, Greet.to_openai_schema
          assert_equal explicit.spec, Greet.spec
        end

        def test_inferred_block_keywords_match_too
          block_tool = Definition.new(:greet) do
            description 'Greets'
            execute { |name:, greeting: 'Hello'| "#{greeting} #{name}" }
          end

          assert_equal Greet.to_json_schema, block_tool.to_json_schema
          assert_equal 'Hi Ada', block_tool.call(name: 'Ada', greeting: 'Hi')
        end

        def test_tool_call_is_injected_and_reserved
          call = Loop::ToolCall.new(id: 'call_7', name: :greet, input: {})

          assert_equal 'Hello Ada', Greet.call(name: 'Ada', tool_call: 'spoofed')
          assert_equal 'Hello Ada call_7', Greet.call_outcome({ 'name' => 'Ada' }, call).text
          refute_includes Greet.spec.parameters.map(&:name), :tool_call
        end

        def test_a_positional_execute_gets_the_hash
          assert_equal({ x: 1, y: 2 }, Echo.call('x' => 1, 'y' => 2))
          assert Echo.call_outcome({ 'x' => 'one' }).is_error
        end

        def test_registry_and_coerce_accept_the_class
          registry = Registry.new
          registered = registry.register(Greet)

          assert_kind_of Greet, registered
          assert_same registered, registry.get(:greet)
          assert_kind_of Greet, Tool.coerce(Greet)
          assert_raises(ArgumentError) { Tool.coerce(String) }
          assert_raises(ArgumentError) { registry.register(String) }
        end

        def test_without_execute_there_is_no_handler
          klass = Class.new(Base) { tool_name 'idle' }

          assert_raises(NoHandlerError) { klass.call({}) }
          assert klass.call_outcome({}).is_error
        end

        def test_progress_outside_a_loop_does_nothing
          assert_nil Greet.new.progress('working')
        end
      end
    end
  end
end
