# frozen_string_literal: true

module Cosmos
  module Llm
    class Agent
      # An {Agent} class used as a tool: a subagent ({SubagentTool}).
      #
      # {#to_tool} builds the tool. The class itself also answers what a
      # tool answers (schemas, +call+, +call_outcome+, ...), through
      # +to_tool+ with no inputs bound, so it can go wherever a tool goes:
      # +chat.with_tools(ResearchAgent)+, +tools ResearchAgent+ in another
      # agent, +Tool::Loop.run(tools: [ResearchAgent])+.
      #
      # @example
      #   class ResearchAgent < Cosmos::Llm::Agent
      #     description 'Researches a question in the docs and reports back'
      #     inputs :workspace
      #     model 'claude-haiku-4-5', provider: :anthropic
      #     tools { [Search.new(workspace)] }
      #   end
      #
      #   class Lead < Cosmos::Llm::Agent
      #     inputs :workspace
      #     tools { [ResearchAgent.to_tool(workspace: workspace)] }
      #   end
      #
      #   lead = Lead.new(workspace: ws)
      #   lead.ask('What changed in 2.0?')
      #   lead.usage                 # the lead's requests and the researcher's
      #   lead.inherited_usage_by_source # => { "research_agent" => Usage }
      module AsTool
        # The tool that runs this agent. It is named {Macros#agent_name},
        # described by {Macros#description}, and takes +task+ (the brief)
        # plus each declared input not given here.
        #
        # @param bound [Hash] inputs fixed for every call
        # @param max_depth [Integer] how many subagents deep this one may
        #   run; a call nested deeper raises {SubagentError}
        # @return [Tool::Definition]
        # @raise [ArgumentError] for an input the agent does not declare, or
        #   one named +task+
        def to_tool(max_depth: SubagentTool::MAX_DEPTH, **bound)
          SubagentTool.build(self, bound, max_depth: max_depth)
        end

        # @!group The class as a tool

        # @return [Hash]
        def to_anthropic_schema = to_tool.to_anthropic_schema

        # @return [Hash]
        def to_openai_schema = to_tool.to_openai_schema

        # @return [Hash]
        def to_json_schema = to_tool.to_json_schema

        # @return [Tool::Spec]
        def spec = to_tool.spec

        # @return [Object]
        def call(params = {}) = to_tool.call(params)

        # @return [Tool::Outcome]
        def call_outcome(input = {}, call = nil) = to_tool.call_outcome(input, call)

        # @return [Symbol]
        def call_effect(input = {}) = to_tool.call_effect(input)

        # @return [Boolean]
        def approval_required?(input = {}, call = nil) = to_tool.approval_required?(input, call)

        # @!endgroup
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
