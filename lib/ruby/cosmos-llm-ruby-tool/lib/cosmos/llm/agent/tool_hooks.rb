# frozen_string_literal: true

require 'delegate'

module Cosmos
  module Llm
    class Agent
      # The +before_tool_call+ / +after_tool_call+ / +around_tool_call+
      # callbacks of an {Agent}. A {Chat} has no tool hooks of its own, so
      # the agent wraps each tool it offers in a {Wrapped} that runs them
      # around the tool's +call_outcome+ (and +resume_outcome+).
      #
      # @api private
      module ToolHooks
        # One declared callback. +if_cond+ / +unless_cond+ are a method name
        # or a proc, run on the agent with the call.
        Callback = Data.define(:kind, :run, :if_cond, :unless_cond) do
          # @return [Boolean]
          def applies?(agent, call)
            (if_cond.nil? || ToolHooks.invoke(agent, if_cond, call)) &&
              (unless_cond.nil? || !ToolHooks.invoke(agent, unless_cond, call))
          end
        end

        # Runs +callable+ (a method name or a proc) on +agent+.
        def self.invoke(agent, callable, *args)
          return agent.send(callable, *args.first(agent.method(callable).arity.abs)) if callable.is_a?(Symbol)

          agent.instance_exec(*args, &callable)
        end

        # Runs +callbacks+ that apply to +call+ around the block.
        def self.around(agent, callbacks, call, &run)
          applicable = callbacks.select { |c| c.applies?(agent, call) }
          applicable.select { |c| c.kind == :before }.each { |c| invoke(agent, c.run, call) }
          chain = applicable.select { |c| c.kind == :around }.reverse.reduce(run) do |inner, c|
            -> { invoke(agent, c.run, call, inner) }
          end
          result = chain.call
          applicable.select { |c| c.kind == :after }.each { |c| invoke(agent, c.run, call, result) }
          result
        end

        # A tool with the agent's callbacks around it. Everything else
        # (schemas, approvals, previews) reaches the tool unchanged.
        class Wrapped < SimpleDelegator
          # @param tool [Object] a tool that answers +call+
          # @param agent [Agent]
          # @param callbacks [Array<Callback>]
          def initialize(tool, agent, callbacks)
            super(tool)
            @agent = agent
            @callbacks = callbacks
          end

          # @return [Object] the tool's outcome, through the callbacks
          def call_outcome(input = {}, call = nil)
            tool = __getobj__
            ToolHooks.around(@agent, @callbacks, call) do
              tool.respond_to?(:call_outcome) ? tool.call_outcome(input, call) : tool.call(input)
            end
          end

          # @return [Object] the resumed outcome, through the callbacks
          def resume_outcome(task, input = {}, call = nil)
            ToolHooks.around(@agent, @callbacks, call) { __getobj__.resume_outcome(task, input, call) }
          end

          # Answers +resume_outcome+ only when the tool does.
          #
          # @return [Boolean]
          def respond_to?(name, include_private = false) # rubocop:disable Style/OptionalBooleanParameter
            return __getobj__.respond_to?(:resume_outcome, include_private) if name == :resume_outcome

            super
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
