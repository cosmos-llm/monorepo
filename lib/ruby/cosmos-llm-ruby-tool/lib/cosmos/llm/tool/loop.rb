# frozen_string_literal: true

require 'json'
require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # A generic multi-turn ReAct-style tool-calling loop.
      #
      # Calls the model with the tools' schemas, checks whether it asked to
      # use any, dispatches each requested call against a Registry (always by
      # +tool.name+ — see the Registry docs for why this matters), appends
      # the results, and repeats until the model stops calling tools or
      # +max_steps+ is reached.
      #
      # This is a generalization of the tool loop app-local code has
      # reimplemented more than once (e.g. cosmos-llm-researcher's
      # +CosmosLlmResearcher::Llm#run_tool_loop+); the shape is the same, but
      # this version speaks Cosmos::Llm::Client directly and dispatches
      # through a Cosmos::Llm::Tool::Registry instead of app-local plumbing.
      #
      # ## History
      #
      # The run is a +Cosmos::Llm::Chat+ over the client. The history is
      # provider-neutral +Cosmos::Llm::Message+ values: the user message,
      # each assistant reply as the client parsed it (text and
      # +Block::ToolUse+), one +:tool+ message per result, and the loop
      # guard's reminders as user messages. The system prompt is the chat's
      # instructions. The client's protocol lowers all of it, and the tool
      # schemas, to its own wire format on every request, so the loop never
      # builds provider JSON and works on every provider the client speaks.
      # A tool result answers the call by the id on its +ToolUse+ block,
      # which is the client's own id (the provider's is +provider_id+).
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
      #   +:aborted+   the approver answered a call with +Decision.abort+
      #
      # ## Approvals and questions
      #
      # A call whose tool requires approval goes to +approver:+ first
      # ({LoopApprovals}); a denial is the call's error result, and an abort
      # answers the turn's remaining calls and ends the run. A run cannot
      # pause, so with no approver such a call is denied, a tool that asks
      # ({Tool.ask}) gets an error result saying so, and so does one that
      # returns a {Task}. Use a +Cosmos::Llm::Chat+ to wait for a person.
      #
      # ## Results
      #
      # Each call's result is an {Outcome}: registry tools run through
      # {Definition#call_outcome}, and a dispatch block's return value goes
      # through {Outcome.from}. Bad arguments, an exception (after the
      # tool's +rescue_from+ handlers) and a Hash with an +error+ come back
      # to the model as an +is_error+ result, not as a raise; an exception
      # is the JSON +{"error": message, "type": class}+. A result can hold
      # images and documents, which the client's protocol lowers inside the
      # tool result (chat completions moves them to a user message after
      # the +tool+ messages).
      #
      # ## Loop guard
      #
      # Each run has a {LoopGuard} (+loop_guard:+, default {LoopPolicy.new}:
      # warn only). A call counts as failed when its {Outcome#failed?}: an
      # error, or a Hash result whose +success+ is false or whose integer
      # +exit_code+ is not zero (the preset +exec+ tool's shape). Whether a success is progress comes from
      # {Definition#call_effect}. A warning appends a user message holding a
      # +<system-reminder>+ after the turn's tool results and emits
      # +:loop_warned+; a halt emits +:loop_halted+ and ends the run with
      # +:loop_detected+. Anthropic and Gemini lower that message into the
      # tool-result turn, after the results; chat completions sends it as a
      # user message after the +tool+ messages.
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
        # A tool call the model requested. +id+ is the id of its
        # +Block::ToolUse+, which the result answers; +provider_id+ is the
        # id the provider gave the call, when it gave one.
        ToolCall = Struct.new(:id, :name, :input, :provider_id, keyword_init: true)

        # Runs the tool loop to completion.
        #
        # @param client [Cosmos::Llm::Client] a configured cosmos-llm client
        #   (anything with +reply+, +provider_slug+ and +model+)
        # @param tools [Registry, Array<Definition, Class>] the tools available to
        #   the model ({Base} subclasses are instantiated).
        #   Dispatch is always keyed by +tool.name+ (via Registry#get), never by a
        #   caller-supplied hash key.
        # @param system [String, nil] system prompt
        # @param user [String, Array<Cosmos::Llm::Block>] initial user message
        # @param max_steps [Integer] hard cap on model turns
        # @param schema [Symbol, nil] deprecated and ignored: the client's
        #   protocol lowers the tool schemas
        # @param format [Symbol, nil] deprecated and ignored: the history is
        #   provider-neutral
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
        #   +{ name:, input:, result:, is_error:, content: }+ per dispatched
        #   call (+result+ is the text, +content+ the outcome's blocks),
        #   +:tool_progress+ with +{ call_id:, name:, message:, value:, total: }+
        #   when a tool calls {Tool.progress}, +:loop_warned+ and
        #   +:loop_halted+ with a {LoopDetection#to_h}.
        # @param stream [Boolean] stream each model turn, reporting chunks to
        #   +on_event+ as +:delta+. The turn is the +Cosmos::Llm::Message+ the
        #   stream adds up to.
        # @param loop_guard [LoopPolicy, Hash, Symbol, false, nil] the loop
        #   guard's policy (see {LoopPolicy.coerce}); +false+ or +:off+ turns
        #   it off.
        # @param events [#<<, nil] receives the run's AgentEvents in their
        #   Rust serde shape (string-keyed hashes: +turn_started+,
        #   +text_delta+, +tool_call_ready+, +tool_output_delta+ (a tool's
        #   progress message), +tool_finished+ (its {Outcome#to_h}), +loop_warned+,
        #   +loop_halted+, +turn_finished+, and +error+ when the model call
        #   raises), for {Tool.classify_run} or a session log.
        # @param approver [#call, nil] asked with an {ApprovalRequest} about
        #   each call whose tool requires approval; returns a {Decision}, or
        #   true / false (see {LoopApprovals})
        # @yield [call] optional block to handle a tool call instead of dispatching
        #   through +tools+. Receives a ToolCall and must return the result content.
        #   Takes priority over registry dispatch when given.
        # @yieldparam call [ToolCall] a normalized tool call to execute
        # @yieldreturn [String, Hash, Cosmos::Llm::Block, Array, Outcome] the
        #   result, read by {Outcome.from}: text, a Hash sent as JSON (an
        #   error when it has +error+), content blocks, or an Outcome
        # @return [Hash] +{ text:, steps_taken:, reason:, usage:, messages:,
        #   loop_detections:, chat: }+ — the model's final text, turns taken,
        #   why the run ended (+:finished+, +:steps+, +:budget+ or
        #   +:loop_detected+), the summed +Cosmos::Llm::Usage+ of every turn,
        #   the history as +Cosmos::Llm::Message+ values (led by the system
        #   message when there is one), every {LoopDetection} in order, and
        #   the +Cosmos::Llm::Chat+ the run used, which can be continued.
        # @raise [ToolNotFoundError] if a call names a tool not present in +tools+
        #   and no block is given
        # @raise [ArgumentError] if +client+ has no +reply+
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
                     session: nil, budget: nil, on_event: nil, loop_guard: nil, events: nil,
                     stream: false, approver: nil, &dispatch)
          deprecated_options(schema: schema, format: format)
          registry = as_registry(tools)
          dispatch ||= ->(call) { registry_dispatch(registry, call) }
          chat = new_chat(client, registry, system)
          chat.add_message(Cosmos::Llm::Message.user(user))
          on_chunk = stream ? ->(chunk) { on_event&.call(:delta, chunk) } : nil

          last_text = ''
          steps_taken = 0
          reason = :finished
          guard = LoopGuard.new(loop_guard)
          detections = []
          log = EventLog.new(events)
          approvals = LoopApprovals.new(approver, registry)

          max_steps.times do |i|
            steps_taken = i + 1
            log.turn_started(steps_taken)
            reply = log.model_call { chat.complete(&on_chunk) }
            text = reply.text.to_s
            last_text = text unless text.empty?
            log.text(text)

            calls = tool_calls(reply)
            if calls.empty?
              on_event&.call(:text, text)
              log.turn_finished(steps_taken, :end_turn)
              reason = :finished
              break
            end

            log.calls_ready(calls)
            outcomes, aborted = run_calls(calls, on_event, log, approvals, &dispatch)
            log.tool_results(calls, outcomes)
            add_results(chat, calls, outcomes)
            warnings, halt = watch_loop(guard, registry, calls, outcomes.map(&:failed?))
            detections.concat(warnings)
            detections << halt if halt

            # A tool that called `finish!` ends the run here rather than at the
            # next model turn, so a `done` call does not cost an extra request.
            stop = if aborted then :aborted
                   elsif session&.finished? then :finished
                   elsif halt then :loop_detected
                   elsif budget && !within_budget?(budget, chat.usage, steps_taken) then :budget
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

            chat.add_message(reminder(warnings)) unless warnings.empty?
            reason = :steps if steps_taken >= max_steps
          end

          { text: last_text, steps_taken: steps_taken, reason: reason, usage: chat.usage,
            messages: history(chat), loop_detections: detections, chat: chat }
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

          def tool_results(calls, outcomes)
            calls.zip(outcomes) do |call, outcome|
              emit('type' => 'tool_finished', 'call_id' => call.id.to_s, 'result' => outcome.to_h)
            end
          end

          # A tool's progress, as the Rust +tool_output_delta+ event.
          def tool_progress(progress)
            emit('type' => 'tool_output_delta', 'call_id' => progress.call_id.to_s, 'chunk' => progress.message)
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

        # The chat a run talks through. Tools go in as schemas only, so the
        # chat offers them and leaves every call to the loop, and each
        # +complete+ is one request.
        #
        # @api private
        def self.new_chat(client, registry, system)
          unless client.respond_to?(:reply)
            raise ArgumentError, "Loop.run needs a Cosmos::Llm::Client, got #{client.class}"
          end

          chat = Cosmos::Llm::Chat.new(client: client, max_steps: 1)
          chat.with_tools(*registry.all.map { |tool| Cosmos::Llm::ToolSchema.normalize(tool) })
          system ? chat.with_instructions(system) : chat
        end
        private_class_method :new_chat

        # @api private
        def self.deprecated_options(**given)
          given.each do |name, value|
            next if value.nil?

            warn("Cosmos::Llm::Tool::Loop.run: #{name}: is ignored; the client's protocol lowers the " \
                 'neutral history and tool schemas', uplevel: 2, category: :deprecated)
          end
        end
        private_class_method :deprecated_options

        # The calls a reply requested, in order.
        #
        # @api private
        def self.tool_calls(reply)
          reply.tool_calls.map do |block|
            ToolCall.new(id: block.id, name: block.name.to_s.to_sym, input: block.input || {},
                         provider_id: block.provider_id)
          end
        end
        private_class_method :tool_calls

        # One +:tool+ message per result, answering its call by id, with the
        # outcome's blocks (text, images, documents) and its +is_error+.
        #
        # @api private
        def self.add_results(chat, calls, outcomes)
          calls.zip(outcomes) do |call, outcome|
            chat.add_message(Cosmos::Llm::Message.tool_result(call.id, outcome.content,
                                                              is_error: outcome.is_error, name: call.name.to_s))
          end
        end
        private_class_method :add_results

        # Tells the model it is looping: a user message after the turn's
        # tool results. Each protocol lowers it so the history stays valid
        # (see "Loop guard" above).
        #
        # @api private
        def self.reminder(warnings)
          Cosmos::Llm::Message.user("<system-reminder>\n#{warnings.map(&:reminder).join("\n")}\n</system-reminder>")
        end
        private_class_method :reminder

        # The history as the model saw it: the system message, when there is
        # one, then the chat's messages.
        #
        # @api private
        def self.history(chat)
          instructions = chat.settings.instructions
          instructions ? [Cosmos::Llm::Message.system(instructions), *chat.messages] : chat.messages
        end
        private_class_method :history

        # @api private
        def self.as_registry(tools)
          return tools if tools.is_a?(Registry)

          registry = Registry.new
          Array(tools).each { |tool| registry.register(tool) }
          registry
        end
        private_class_method :as_registry

        # @api private
        def self.registry_dispatch(registry, call)
          tool = registry.get(call.name)
          raise ToolNotFoundError, "No tool registered for '#{call.name}'" unless tool

          tool.call_outcome(call.input, call)
        end
        private_class_method :registry_dispatch

        # @api private
        def self.within_budget?(budget, usage, steps)
          budget.lambda? && budget.arity == 1 ? budget.call(usage) : budget.call(usage, steps)
        end
        private_class_method :within_budget?

        # Runs each call the approvals allow under {Tool.with_call}, so the
        # tool can report progress, and returns an {Outcome} per call, in
        # order, and whether a call was aborted. Whatever the dispatch
        # returns goes through {Outcome.from}; an exception it raises
        # becomes a structured error outcome the model can read.
        # @api private
        def self.run_calls(calls, on_event, log, approvals, &dispatch)
          aborted = false
          outcomes = calls.map do |call|
            decision = aborted ? Decision.abort : approvals.decide(call)
            aborted ||= decision.type == :abort
            outcome = decision.allowed? ? run_call(call, on_event, log, &dispatch) : refusal(decision)
            on_event&.call(:tool, { name: call.name, input: call.input, result: outcome.text,
                                    is_error: outcome.is_error, content: outcome.content })
            outcome
          end
          [outcomes, aborted]
        end
        private_class_method :run_calls

        # @api private
        def self.run_call(call, on_event, log, &dispatch)
          on_progress = lambda do |progress|
            on_event&.call(:tool_progress, progress.to_h.transform_keys(&:to_sym))
            log.tool_progress(progress)
          end
          value = Tool.with_call(call, on_progress: on_progress) { dispatch.call(call) }
          return Outcome.error('error' => "#{call.name} returned a task; #{CANNOT_WAIT}") if value.is_a?(Task)

          Outcome.from(value)
        rescue ToolNotFoundError
          raise
        rescue InputRequiredError => e
          Outcome.error('error' => "#{call.name} asked \"#{e.request.prompt}\"; #{CANNOT_WAIT}")
        rescue StandardError => e
          Outcome.raised(e.is_a?(ExecutionError) && e.cause ? e.cause : e)
        end
        private_class_method :run_call

        # Why a run cannot wait for a person or a task.
        CANNOT_WAIT = 'this run cannot wait for it (use a Cosmos::Llm::Chat)'

        # @api private
        def self.refusal(decision)
          text = case decision.type
                 when :abort then Cosmos::Llm::ChatInput::ABORTED
                 else decision.reason ? "Denied: #{decision.reason}" : 'Denied by the approver.'
                 end
          Outcome.error('error' => text)
        end
        private_class_method :refusal
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
