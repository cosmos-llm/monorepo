# frozen_string_literal: true

# Main entry point for the Cosmos::Llm::Tool module.
#
# This module provides a comprehensive tool system for Large Language Models,
# enabling function calling, tool registration, execution management, and
# schema generation for various LLM providers.
#
# The module uses Zeitwerk for efficient autoloading of its components.
#
# ## Basic Usage
#
# ```ruby
# require 'cosmos/llm/tool'
#
# # Define a tool
# calculator = Cosmos::Llm::Tool.define(:calculator) do
#   description 'Performs basic arithmetic operations'
#
#   parameter :operation, type: :string, enum: %w[add subtract multiply divide], required: true
#   parameter :a, type: :number, required: true
#   parameter :b, type: :number, required: true
#
#   execute do |params|
#     a = params[:a]
#     b = params[:b]
#     case params[:operation]
#     when 'add' then a + b
#     when 'subtract' then a - b
#     when 'multiply' then a * b
#     when 'divide' then a / b
#     end
#   end
# end
#
# # Use the tool
# result = calculator.call(operation: 'add', a: 5, b: 3)
# puts result # => 8
#
# # Generate schema for different providers
# puts calculator.to_openai_schema
# puts calculator.to_anthropic_schema
# ```
#
# ## Class tools
#
# ```ruby
# class Weather < Cosmos::Llm::Tool::Base
#   description 'Current weather for a city'
#   string :city, required: true
#   array :fields, of: :string
#   rescue_from(KeyError) { |e| { error: "unknown city: #{e.message}" } }
#
#   def execute(city:, fields: nil) = WeatherApi.fetch(city, fields)
# end
#
# Cosmos::Llm::Tool::Loop.run(client: client, tools: [Weather], user: 'Weather in Oslo?')
# ```
#
# A tool returns a String, a Hash (sent as JSON), content blocks
# (+Tool.image+, +Tool.attachment+) or an {Cosmos::Llm::Tool::Outcome}.
#
# @see Cosmos::Llm::Tool::Definition For defining tools
# @see Cosmos::Llm::Tool::Base For tools written as classes
# @see Cosmos::Llm::Tool::Spec For the data half of a tool
# @see Cosmos::Llm::Tool::Registry For managing tool collections

# require 'zeitwerk'
# loader = Zeitwerk::Loader.new
# loader.tag = File.basename(__FILE__, '.rb')
# loader.inflector = Zeitwerk::GemInflector.new(__FILE__)
# loader.push_dir("#{File.dirname(__FILE__)}/../../..")

require 'cosmos/llm/tool/version'

module Cosmos
  module Llm
    # The Tool module provides a comprehensive tool system for LLMs.
    #
    # This module serves as the main entry point for the Cosmos LLM Tool gem, offering:
    # - Tool definition DSL
    # - Parameter validation and type checking
    # - Schema generation for multiple LLM providers
    # - Tool registry and discovery
    # - Execution management and error handling
    #
    # @example Defining and using a tool
    #   tool = Cosmos::Llm::Tool.define(:weather) do
    #     description 'Get current weather for a location'
    #     parameter :location, type: :string, required: true
    #     execute { |params| "Weather in #{params[:location]}: Sunny" }
    #   end
    #
    # @see Cosmos::Llm::Tool::Definition
    # @see Cosmos::Llm::Tool::Registry
    module Tool
      class << self
        # @return [Registry] The global tool registry
        attr_accessor :registry

        # Returns the global tool registry.
        #
        # @return [Registry] The global registry instance
        def global_registry
          @registry ||= Registry.new # rubocop:disable Naming/MemoizedInstanceVariableName
        end

        # The {Definition} a tool argument stands for: a Definition as it is,
        # a new instance of a {Base} subclass, or the tool of an
        # +Cosmos::Llm::Agent+ class (+to_tool+).
        #
        # @param tool [Definition, Class]
        # @return [Definition]
        # @raise [ArgumentError] for anything else
        def coerce(tool)
          return tool if tool.is_a?(Definition)
          return tool.new if tool.is_a?(Class) && tool < Base
          return tool.to_tool if tool.is_a?(Class) && tool.respond_to?(:to_tool)

          raise ArgumentError, "Expected a Tool::Definition or Tool::Base subclass, got #{tool.inspect}"
        end

        # Defines a new tool and optionally registers it globally.
        #
        # This is a convenience method that creates a new tool definition
        # using the DSL and optionally adds it to the global registry.
        #
        # @param name [Symbol, String] The name of the tool
        # @param register [Boolean] Whether to register the tool globally
        # @yield The block to configure the tool
        # @return [Definition] The tool definition
        # @example Define a simple tool
        #   tool = Cosmos::Llm::Tool.define(:greet) do
        #     description 'Greets a person'
        #     parameter :name, type: :string
        #     execute { |params| "Hello, #{params[:name]}!" }
        #   end
        def define(name, register: true, &)
          tool = Definition.new(name, &)
          global_registry.register(tool) if register
          tool
        end

        # Retrieves a tool from the global registry.
        #
        # @param name [Symbol, String] The name of the tool
        # @return [Definition, nil] The tool definition or nil if not found
        # @example Get a registered tool
        #   tool = Cosmos::Llm::Tool.get(:calculator)
        def get(name)
          global_registry.get(name)
        end

        # Lists all registered tools.
        #
        # @return [Array<Definition>] Array of all registered tools
        def all
          global_registry.all
        end

        # Clears all tools from the global registry.
        #
        # @return [void]
        def clear!
          global_registry.clear
        end
      end
    end
  end
end

require 'cosmos/llm/tool/errors'
require 'cosmos/llm/tool/schema_check'
require 'cosmos/llm/tool/parameter'
require 'cosmos/llm/tool/handler_signature'
require 'cosmos/llm/tool/human_input'
require 'cosmos/llm/tool/ask_user'
require 'cosmos/llm/tool/definition'
require 'cosmos/llm/tool/base'
require 'cosmos/llm/tool/spec'
require 'cosmos/llm/tool/outcome'
require 'cosmos/llm/tool/untrusted'
require 'cosmos/llm/tool/search'
require 'cosmos/llm/tool/call_context'
require 'cosmos/llm/tool/attachment'
require 'cosmos/llm/tool/registry'
require 'cosmos/llm/tool/schemas'
require 'cosmos/llm/tool/executor'
require 'cosmos/llm/tool/session'
require 'cosmos/llm/tool/progress'
require 'cosmos/llm/tool/loop_guard'
require 'cosmos/llm/tool/idempotency_keys'
require 'cosmos/llm/tool/shell_effect'
require 'cosmos/llm/tool/failure'
require 'cosmos/llm/tool/approval_policy'
require 'cosmos/llm/tool/loop_approvals'
require 'cosmos/llm/tool/loop_questions'
require 'cosmos/llm/tool/deadline'
require 'cosmos/llm/tool/rounds'
require 'cosmos/llm/tool/loop'
require 'cosmos/llm/tool/completion'
require 'cosmos/llm/tool/contract'
require 'cosmos/llm/tool/loop_output'
require 'cosmos/llm/tool/loop_run'
require 'cosmos/llm/tool/loop_verdict'
require 'cosmos/llm/tool/loop_deadline'
require 'cosmos/llm/tool/run_retry'
require 'cosmos/llm/tool/ledger'
require 'cosmos/llm/tool/replay'
require 'cosmos/llm/agent'

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
