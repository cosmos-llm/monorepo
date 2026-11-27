# frozen_string_literal: true

require 'json'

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
      #   +:loop_detected+  the loop guard, in +:halt+ mode, saw the model
      #                repeating failing calls without progress
      #
      # ## Loop guard
      #
      # Each run has a {LoopGuard} (+loop_guard:+, default {LoopPolicy.new}:
      # warn only). A call counts as failed when it raised, or returned a Hash
      # whose +success+ is false or whose integer +exit_code+ is not zero (the
      # preset +exec+ tool's shape). Whether a success is progress comes from
      # {Definition#call_effect}. A warning appends a +<system-reminder>+ to the
      # history after the turn's tool results and emits +:loop_warned+; a halt
      # emits +:loop_halted+ and ends the run with +:loop_detected+.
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
        # @param budget [Proc, nil] called after each turn with the usage totals
        #   accumulated so far (+{ prompt_tokens:, completion_tokens:, total_tokens:,
        #   steps: }+). Returning false stops the run with +:budget+. OpenAI,
        #   Anthropic and Gemini usage keys are all understood; tokens are zero
        #   for providers that report no usage.
        # @param on_event [Proc, nil] called with +(kind, payload)+ as the run
        #   proceeds: +:text+ with the assistant's text, +:tool+ with
        #   +{ name:, input:, result: }+ per dispatched call, +:loop_warned+ and
        #   +:loop_halted+ with a {LoopDetection#to_h}.
        # @param loop_guard [LoopPolicy, Hash, Symbol, false, nil] the loop
        #   guard's policy (see {LoopPolicy.coerce}); +false+ or +:off+ turns
        #   it off.
        # @param events [#<<, nil] receives the run's AgentEvents in their
        #   Rust serde shape (string-keyed hashes: +turn_started+,
        #   +text_delta+, +tool_call_ready+, +tool_finished+, +loop_warned+,
        #   +loop_halted+, +turn_finished+, and +error+ when the model call
        #   raises), for {Tool.classify_run} or a session log.
        # @yield [call] optional block to handle a tool call instead of dispatching
        #   through +tools+. Receives a ToolCall and must return the result content.
        #   Takes priority over registry dispatch when given.
        # @yieldparam call [ToolCall] a normalized tool call to execute
        # @yieldreturn [String] the tool result content
        # @return [Hash] +{ text:, steps_taken:, reason:, usage:, messages:,
        #   loop_detections: }+ — the model's final text, turns taken, why the
        #   run ended (+:finished+, +:steps+, +:budget+ or +:loop_detected+),
        #   accumulated token usage, the full message history, and every
        #   {LoopDetection} in order.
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
        #            budget: ->(u) { u[:total_tokens] < 100_000 })
        def self.run(client:, tools:, user:, system: nil, max_steps: 10, schema: nil, format: nil,
                     session: nil, budget: nil, on_event: nil, loop_guard: nil, events: nil, &dispatch)
          format ||= history_format(client)
          registry = as_registry(tools)
          tool_schemas = registry.all.map { |tool| tool_schema(tool, schema || format) }
          dispatch ||= ->(call) { registry_dispatch(registry, call) }

          messages = []
          messages << { role: 'system', content: system } if system
          messages << { role: 'user', content: user }
          last_text = ''
          steps_taken = 0
          usage = { prompt_tokens: 0, completion_tokens: 0, total_tokens: 0, steps: 0 }
          reason = :finished
          guard = LoopGuard.new(loop_guard)
          detections = []
          log = EventLog.new(events)

          max_steps.times do |i|
            steps_taken = i + 1
            log.turn_started(steps_taken)
            response = log.model_call { client.completion(messages: messages, tools: tool_schemas) }
            last_text = response.text.to_s unless response.text.to_s.empty?
            accumulate_usage(usage, response, steps_taken)
            log.text(response.text.to_s)

            calls = normalize_tool_calls(response)
            if calls.empty?
              on_event&.call(:text, response.text.to_s)
              log.turn_finished(steps_taken, :end_turn)
              reason = :finished
              break
            end

            log.calls_ready(calls)
            results, failed, errored = run_calls(calls, on_event, &dispatch)
            log.tool_results(calls, results, errored)
            messages.concat(tool_turn(format, response.text.to_s, calls, results))
            warnings, halt = watch_loop(guard, registry, calls, failed)
            detections.concat(warnings)
            detections << halt if halt

            # A tool that called `finish!` ends the run here rather than at the
            # next model turn, so a `done` call does not cost an extra request.
            stop = if session&.finished? then :finished
                   elsif halt then :loop_detected
                   elsif budget && !budget.call(usage) then :budget
                   end
            warnings.each do |d|
              on_event&.call(:loop_warned, d.to_h)
              log.loop_event('loop_warned', d)
            end
            if stop == :loop_detected
              on_event&.call(:loop_halted, halt.to_h)
              log.loop_event('loop_halted', halt)
            end
            log.turn_finished(steps_taken, stop || (steps_taken >= max_steps ? :steps : :tool_use))
            if stop
              reason = stop
              break
            end

            add_loop_reminder(format, messages, warnings) unless warnings.empty?
            reason = :steps if steps_taken >= max_steps
          end

          { text: last_text, steps_taken: steps_taken, reason: reason, usage: usage, messages: messages,
            loop_detections: detections }
        end

        # Writes a run's AgentEvents, in the Rust serde shape, to a sink.
        # Does nothing without one.
        # @api private
        class EventLog
          def initialize(sink)
            @sink = sink
          end

          def turn_started(turn)
            emit('type' => 'turn_started', 'turn' => turn)
          end

          # Runs the model call; an error is logged, then raised again.
          def model_call
            yield
          rescue StandardError => e
            emit('type' => 'error', 'message' => e.message, 'retryable' => Cosmos::Llm::Failure.retryable?(e))
            raise
          end

          def text(text)
            emit('type' => 'text_delta', 'text' => text) unless text.empty?
          end

          def calls_ready(calls)
            calls.each do |call|
              emit('type' => 'tool_call_ready', 'call_id' => call.id.to_s, 'name' => call.name.to_s,
                   'input' => call.input)
            end
          end

          def tool_results(calls, results, errored)
            calls.each_with_index do |call, i|
              emit('type' => 'tool_finished', 'call_id' => call.id.to_s,
                   'result' => { 'content' => [{ 'type' => 'text', 'text' => results[i] }], 'is_error' => errored[i] })
            end
          end

          def loop_event(type, detection)
            emit('type' => type, 'detection' => detection.to_h)
          end

          def turn_finished(turn, stop)
            emit('type' => 'turn_finished', 'turn' => turn, 'stop' => { 'type' => stop.to_s })
          end

          private

          def emit(event)
            @sink << event if @sink
          end
        end
        private_constant :EventLog

        # Feeds one turn's calls to the guard. Returns the warnings and the
        # first halt, if any.
        # @api private
        def self.watch_loop(guard, registry, calls, failed)
          warnings = []
          halt = nil
          calls.zip(failed).each do |call, call_failed|
            effect = registry.get(call.name)&.call_effect(call.input) || :unknown
            detection = guard.observe(CallObservation.of(call.name, call.input, effect: effect, failed: call_failed))
            next unless detection

            detection.halt? ? (halt ||= detection) : warnings << detection
          end
          [warnings, halt]
        end
        private_class_method :watch_loop

        # Tells the model it is looping. Goes after the turn's tool results,
        # so the history stays valid for every provider: in the Anthropic
        # format it joins the tool-result turn as a text block, in the OpenAI
        # format it is a user message after the tool messages.
        # @api private
        def self.add_loop_reminder(format, messages, warnings)
          text = "<system-reminder>\n#{warnings.map(&:reminder).join("\n")}\n</system-reminder>"
          last = messages.last
          if format == :openai || !last[:content].is_a?(Array)
            messages << { role: 'user', content: text }
          else
            last[:content] << { 'type' => 'text', 'text' => text }
          end
        end
        private_class_method :add_loop_reminder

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

          tool.call(call.input)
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

        # Adds a response's token usage to the running totals.
        #
        # Providers vary in what they report and some report nothing at all, so
        # every field is read defensively — a missing usage block leaves the
        # totals untouched rather than raising partway through a run.
        #
        # @api private
        def self.accumulate_usage(usage, response, steps)
          usage[:steps] = steps
          return unless response.respond_to?(:usage)

          reported = usage_hash(response.usage)
          return if reported.empty?

          prompt = usage_field(reported, USAGE_KEYS[:prompt_tokens])
          completion = usage_field(reported, USAGE_KEYS[:completion_tokens])
          total = usage_field(reported, USAGE_KEYS[:total_tokens])
          total ||= prompt.to_i + completion.to_i if prompt || completion

          usage[:prompt_tokens] += prompt.to_i
          usage[:completion_tokens] += completion.to_i
          usage[:total_tokens] += total.to_i
        end
        private_class_method :accumulate_usage

        # Usage keys per field, in lookup order: OpenAI chat-completions,
        # Anthropic, then Gemini.
        USAGE_KEYS = {
          prompt_tokens: %w[prompt_tokens input_tokens promptTokenCount],
          completion_tokens: %w[completion_tokens output_tokens candidatesTokenCount],
          total_tokens: %w[total_tokens totalTokenCount]
        }.freeze
        private_constant :USAGE_KEYS

        # @api private
        def self.usage_hash(reported)
          return reported if reported.is_a?(Hash)
          return reported.to_h if reported.respond_to?(:to_h)

          {}
        end
        private_class_method :usage_hash

        # @api private
        def self.usage_field(reported, names)
          names.each do |name|
            value = reported[name] || reported[name.to_sym]
            return value unless value.nil?
          end
          nil
        end
        private_class_method :usage_field

        # Runs each call. Returns, in call order, the result strings, whether
        # each failed (raised, or reported failure), and whether each raised.
        # A raising tool becomes a "Tool error" result the model can read.
        # @api private
        def self.run_calls(calls, on_event = nil, &dispatch)
          outcomes = calls.map do |call|
            outcome = begin
              raw = dispatch.call(call)
              [raw.to_s, failed_result?(raw), false]
            rescue ToolNotFoundError
              raise
            rescue StandardError => e
              ["Tool error: #{e.message}", true, true]
            end
            on_event&.call(:tool, { name: call.name, input: call.input, result: outcome[0] })
            outcome
          end
          outcomes.empty? ? [[], [], []] : outcomes.transpose
        end
        private_class_method :run_calls

        # Whether a tool's return value reports failure: a Hash whose
        # +success+ is false or whose integer +exit_code+ is not zero.
        # @api private
        def self.failed_result?(raw)
          return false unless raw.is_a?(Hash)

          success = raw.key?(:success) ? raw[:success] : raw['success']
          code = raw.key?(:exit_code) ? raw[:exit_code] : raw['exit_code']
          success == false || (code.is_a?(Integer) && !code.zero?)
        end
        private_class_method :failed_result?
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
