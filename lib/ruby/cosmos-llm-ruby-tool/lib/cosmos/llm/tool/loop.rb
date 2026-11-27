# frozen_string_literal: true

require 'json'
require 'cosmos/llm/usage'

module Cosmos
  module Llm
    module Tool
      # A generic multi-turn ReAct-style tool-calling loop.
      #
      # Calls the model with a tool schema, checks whether it asked to use any
      # tools (+response.tool_use?+), dispatches each requested call against a
      # Registry (always by +tool.name+ — see the Registry docs for why this
      # matters), appends the results as +tool_result+ content blocks, and
      # repeats until the model stops calling tools or +max_steps+ is
      # reached.
      #
      # This is a generalization of the tool loop app-local code has
      # reimplemented more than once (e.g. cosmos-llm-researcher's
      # +CosmosLlmResearcher::Llm#run_tool_loop+); the shape is the same, but
      # this version speaks Cosmos::Llm::Client directly and dispatches
      # through a Cosmos::Llm::Tool::Registry instead of app-local plumbing.
      #
      # It speaks the cosmos-llm provider-neutral response shape
      # (+response.tool_use?+, +response.tool_calls+ ->
      # +[{ 'id', 'name', 'input' }]+, +response.text+, +response.usage+).
      #
      # ## History format
      #
      # Tool turns are written back into the history in the format the
      # provider expects, chosen by +format:+:
      #
      #   +:anthropic+  assistant +tool_use+ blocks, then a user turn of
      #                 +tool_result+ blocks (Anthropic; Google translates these)
      #   +:openai+     assistant +tool_calls+, then one +role: 'tool'+ message
      #                 per result (OpenAI and every chat-completions provider)
      #
      # When +format:+ is omitted it is picked from +client.provider+:
      # Anthropic and Google get +:anthropic+, everything else +:openai+. A
      # client without a +provider+ gets +:anthropic+. The system prompt is
      # sent as a leading +role: 'system'+ message, which every provider
      # accepts (Anthropic hoists it to its top-level +system+ field).
      #
      # ## Why a run ends
      #
      # A run reports +:reason+ rather than merely stopping, because "the
      # model decided it was finished" and "it hit the step cap" mean very
      # different things when reading a run afterwards, and a bare step count
      # cannot tell them apart:
      #
      #   +:finished+  the model stopped calling tools, or a tool called
      #                +Session#finish!+
      #   +:steps+     +max_steps+ was reached with the model still working
      #   +:budget+    the +budget+ callback stopped the run mid-flight
      #
      # @example Run a tool loop against the Anthropic provider
      #   client = Cosmos::Llm::Client.new(:anthropic, model: 'claude-3-5-sonnet-20240620')
      #   registry = Cosmos::Llm::Tool::Registry.new
      #   registry.register(Cosmos::Llm::Tool::Preset.webfetch)
      #
      #   result = Cosmos::Llm::Tool::Loop.run(
      #     client: client,
      #     tools: registry,
      #     system: 'You are a research assistant.',
      #     user: 'Summarize https://example.com',
      #     max_steps: 10
      #   )
      #   puts result[:text]
      #   puts result[:steps_taken]
      module Loop
        # A tool call surfaced by the model, normalized across providers.
        ToolCall = Struct.new(:id, :name, :input, keyword_init: true)

        # Runs the tool loop to completion.
        #
        # @param client [Cosmos::Llm::Client] a configured cosmos-llm client
        # @param tools [Registry, Array<Definition>] the tools available to the model.
        #   Dispatch is always keyed by +tool.name+ (via Registry#get), never by a
        #   caller-supplied hash key.
        # @param system [String, nil] system prompt
        # @param user [String] initial user message
        # @param max_steps [Integer] hard cap on model turns
        # @param schema [Symbol, nil] which tool schema to send to the provider
        #   (+:anthropic+ or +:openai+). Defaults to match +format+.
        # @param format [Symbol, nil] how tool turns are written into the
        #   history (+:anthropic+ or +:openai+). Defaults from +client.provider+;
        #   see "History format" above.
        # @param session [Session, nil] per-run state shared with the tools. When
        #   given, the loop stops as soon as +session.finished?+ is true, which is
        #   how a +done+ tool ends a run before +max_steps+.
        # @param budget [Proc, nil] called after each turn with the usage
        #   accumulated so far, a +Cosmos::Llm::Usage+, and (when it takes two
        #   arguments) the number of turns taken. Returning false stops the run
        #   with +:budget+. A count no turn reported is nil, not 0, so compare
        #   with +usage.total_tokens.to_i+.
        # @param on_event [Proc, nil] called with +(kind, payload)+ as the run
        #   proceeds: +:delta+ with each +Cosmos::Llm::StreamChunk+ when
        #   streaming, +:text+ with the assistant's text, +:tool+ with
        #   +{ name:, input:, result: }+ per dispatched call.
        # @param stream [Boolean] stream each model turn (+client.stream+),
        #   reporting chunks to +on_event+ as +:delta+. The turn is then read
        #   from the +Cosmos::Llm::Message+ the stream returns.
        # @yield [call] optional block to handle a tool call instead of dispatching
        #   through +tools+. Receives a ToolCall and must return the result content.
        #   Takes priority over registry dispatch when given.
        # @yieldparam call [ToolCall] a normalized tool call to execute
        # @yieldreturn [String] the tool result content
        # @return [Hash] +{ text:, steps_taken:, reason:, usage:, messages: }+ —
        #   the model's final text, turns taken, why the run ended (+:finished+,
        #   +:steps+, or +:budget+), the summed +Cosmos::Llm::Usage+ of every
        #   turn, and the full message history.
        # @raise [ToolNotFoundError] if a call names a tool not present in +tools+
        #   and no block is given
        # @example Dispatch through a registry
        #   Loop.run(client: client, tools: registry, system: sys, user: msg, max_steps: 5)
        # @example Dispatch through a custom block
        #   Loop.run(client: client, tools: registry, system: sys, user: msg, max_steps: 5) do |call|
        #     "handled #{call.name}"
        #   end
        # @example Stop on a token ceiling
        #   Loop.run(client: client, tools: registry, user: msg,
        #            budget: ->(usage) { usage.total_tokens.to_i < 100_000 })
        # @example Stop after two turns
        #   Loop.run(client: client, tools: registry, user: msg, budget: ->(_usage, steps) { steps < 2 })
        def self.run(client:, tools:, user:, system: nil, max_steps: 10, schema: nil, format: nil,
                     session: nil, budget: nil, on_event: nil, stream: false, &dispatch)
          format ||= history_format(client)
          registry = as_registry(tools)
          tool_schemas = registry.all.map { |tool| tool_schema(tool, schema || format) }
          dispatch ||= ->(call) { registry_dispatch(registry, call) }

          messages = []
          messages << { role: 'system', content: system } if system
          messages << { role: 'user', content: user }
          last_text = ''
          steps_taken = 0
          usage = nil
          reason = :finished

          max_steps.times do |i|
            steps_taken = i + 1
            response = model_turn(client, { messages: messages, tools: tool_schemas }, stream, on_event)
            last_text = response.text.to_s unless response.text.to_s.empty?
            usage = add_usage(usage, response)

            calls = normalize_tool_calls(response)
            if calls.empty?
              on_event&.call(:text, response.text.to_s)
              reason = :finished
              break
            end

            results = run_calls(calls, on_event, &dispatch)
            messages.concat(tool_turn(format, response.text.to_s, calls, results))

            # A tool that called `finish!` ends the run here rather than at the
            # next model turn, so a `done` call does not cost an extra request.
            if session&.finished?
              reason = :finished
              break
            end

            if budget && !within_budget?(budget, usage, steps_taken)
              reason = :budget
              break
            end

            reason = :steps if steps_taken >= max_steps
          end

          { text: last_text, steps_taken: steps_taken, reason: reason, usage: usage || empty_usage,
            messages: messages }
        end

        # One model turn: a completion, or a stream whose chunks go to
        # +on_event+ as +:delta+.
        #
        # @api private
        def self.model_turn(client, params, stream, on_event)
          return client.completion(params) unless stream

          StreamedTurn.new(client.stream(params) { |chunk| on_event&.call(:delta, chunk) })
        end
        private_class_method :model_turn

        # A streamed turn's +Cosmos::Llm::Message+, read through the response
        # readers the loop uses. Tool calls carry the provider's id, which is
        # what the history written back to the provider must name.
        StreamedTurn = Struct.new(:message) do
          def text
            message.text
          end

          def tool_use?
            message.tool_call?
          end

          def tool_calls
            message.tool_calls.map { |c| { 'id' => c.provider_id || c.id, 'name' => c.name, 'input' => c.input } }
          end

          def usage
            message.meta[:usage]
          end
        end
        private_constant :StreamedTurn

        # @api private
        def self.as_registry(tools)
          return tools if tools.is_a?(Registry)

          registry = Registry.new
          Array(tools).each { |tool| registry.register(tool) }
          registry
        end
        private_class_method :as_registry

        # Providers whose request translation understands Anthropic content
        # blocks. Every other provider speaks OpenAI chat-completions.
        ANTHROPIC_FORMAT_PROVIDERS = %w[
          Cosmos::Llm::Providers::Anthropic
          Cosmos::Llm::Providers::Google
        ].freeze
        private_constant :ANTHROPIC_FORMAT_PROVIDERS

        # @api private
        def self.history_format(client)
          return :anthropic unless client.respond_to?(:provider) && client.provider

          names = client.provider.class.ancestors.map(&:name)
          names.intersect?(ANTHROPIC_FORMAT_PROVIDERS) ? :anthropic : :openai
        end
        private_class_method :history_format

        # @api private
        def self.tool_schema(tool, schema)
          case schema
          when :openai then tool.to_openai_schema
          else tool.to_anthropic_schema
          end
        end
        private_class_method :tool_schema

        # @api private
        def self.registry_dispatch(registry, call)
          tool = registry.get(call.name)
          raise ToolNotFoundError, "No tool registered for '#{call.name}'" unless tool

          tool.call(call.input).to_s
        end
        private_class_method :registry_dispatch

        # @api private
        def self.normalize_tool_calls(response)
          return [] unless response.respond_to?(:tool_use?) && response.tool_use?
          return [] unless response.respond_to?(:tool_calls)

          Array(response.tool_calls).map do |call|
            ToolCall.new(
              id: call['id'] || call[:id],
              name: (call['name'] || call[:name]).to_s.to_sym,
              input: call['input'] || call[:input] || {}
            )
          end
        end
        private_class_method :normalize_tool_calls

        # The messages that record one tool round: the assistant's calls and
        # the results, in the provider's history format. Tool-use ids are
        # round-tripped so each result pairs with its call.
        # @api private
        def self.tool_turn(format, text, calls, results)
          if format == :openai
            openai_tool_turn(text, calls, results)
          else
            anthropic_tool_turn(text, calls, results)
          end
        end
        private_class_method :tool_turn

        # @api private
        def self.anthropic_tool_turn(text, calls, results)
          blocks = []
          blocks << { 'type' => 'text', 'text' => text } unless text.empty?
          calls.each do |call|
            blocks << { 'type' => 'tool_use', 'id' => call.id, 'name' => call.name.to_s, 'input' => call.input }
          end
          result_blocks = calls.zip(results).map do |call, result|
            { 'type' => 'tool_result', 'tool_use_id' => call.id, 'content' => result }
          end
          [{ role: 'assistant', content: blocks }, { role: 'user', content: result_blocks }]
        end
        private_class_method :anthropic_tool_turn

        # @api private
        def self.openai_tool_turn(text, calls, results)
          tool_calls = calls.map do |call|
            { 'id' => call.id, 'type' => 'function',
              'function' => { 'name' => call.name.to_s, 'arguments' => JSON.generate(call.input) } }
          end
          assistant = { role: 'assistant', content: text.empty? ? nil : text, tool_calls: tool_calls }
          tool_messages = calls.zip(results).map do |call, result|
            { role: 'tool', tool_call_id: call.id, content: result }
          end
          [assistant, *tool_messages]
        end
        private_class_method :openai_tool_turn

        # Adds a response's usage to the running total. Whatever the response
        # reports goes through +Usage.coerce+, so a +Usage+, a provider's raw
        # hash or an object with token readers all work; a response with no
        # usage leaves the total as it was.
        #
        # @api private
        def self.add_usage(total, response)
          reported = response.respond_to?(:usage) ? Cosmos::Llm::Usage.coerce(response.usage) : nil
          return total if reported.nil?

          total.nil? ? reported : total + reported
        end
        private_class_method :add_usage

        # @api private
        def self.empty_usage
          Cosmos::Llm::Usage.new(source: :derived)
        end
        private_class_method :empty_usage

        # @api private
        def self.within_budget?(budget, usage, steps)
          usage ||= empty_usage
          budget.lambda? && budget.arity == 1 ? budget.call(usage) : budget.call(usage, steps)
        end
        private_class_method :within_budget?

        # Runs each call and returns the result strings, in call order. A
        # failing tool becomes a "Tool error" result the model can read.
        # @api private
        def self.run_calls(calls, on_event = nil, &dispatch)
          calls.map do |call|
            result = begin
              dispatch.call(call)
            rescue ToolNotFoundError
              raise
            rescue StandardError => e
              "Tool error: #{e.message}"
            end
            on_event&.call(:tool, { name: call.name, input: call.input, result: result })
            result.to_s
          end
        end
        private_class_method :run_calls
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
