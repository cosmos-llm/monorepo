# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      module Loop
        # One run of the tool loop, as separate verbs: {#generate} makes one
        # model turn, {#run_tools} runs its calls and checks the guards
        # (session, loop guard, budget, step cap), {#step} does whichever is
        # next, and {#complete} steps until the run ends. {Loop.run} is
        # {Loop.start} then {#complete}.
        #
        # The history lives in {#chat}; what decides the next move is read
        # from it ({Cosmos::Llm::Chat#pending_tool_calls}). The run's own
        # counters (steps, the loop guard, the approvals granted for the
        # run, {#reason}) live here, so a run is continued with the same
        # object; to pause across processes, use a +Chat+ instead.
        #
        # @example Look at each turn before its tools run
        #   run = Cosmos::Llm::Tool::Loop.start(client: client, tools: registry, user: 'Tidy the repo')
        #   until run.done?
        #     reply = run.generate
        #     break if run.done?
        #     puts reply.tool_calls.map(&:name).inspect
        #     run.run_tools
        #   end
        #   run.result[:reason] # => :finished
        class Run
          # @return [Cosmos::Llm::Chat] the run's history
          attr_reader :chat

          # @return [Integer] model turns taken
          attr_reader :steps_taken

          # @return [Symbol, nil] why the run ended (see {Loop}), nil while
          #   it runs
          attr_reader :reason

          # @api private
          # @see Loop.start
          def initialize(client:, tools:, user:, system:, max_steps:, options:, &dispatch)
            @registry = Run.registry_of(tools)
            @dispatch = dispatch || ->(call) { registry_dispatch(call) }
            @chat = new_chat(client, system)
            @chat.add_message(Cosmos::Llm::Message.user(user))
            @max_steps = max_steps
            @session, @budget, @on_event, @cancel = options.values_at(:session, :budget, :on_event, :cancel)
            @on_chunk = options[:stream] ? ->(chunk) { @on_event&.call(:delta, chunk) } : nil
            @guard = LoopGuard.new(options[:loop_guard])
            @log = EventLog.new(options[:events])
            @approvals = LoopApprovals.new(options[:approver], @registry)
            @steps_taken = 0
            @last_text = ''
            @detections = []
            @halted = nil
          end

          # Whether the run has ended ({#reason} is set).
          #
          # @return [Boolean]
          def done? = !@reason.nil?

          # One model turn: one request, no tools. A reply without tool
          # calls ends the run with +:finished+. A cancel of the run's
          # token ends it with +:interrupted+; the text streamed so far is
          # kept in the chat and returned.
          #
          # @return [Cosmos::Llm::Message, nil] the reply (nil when a cancel
          #   left nothing)
          # @raise [Cosmos::Llm::HistoryError] while the last turn's calls
          #   have no results ({#run_tools} first)
          def generate
            @steps_taken += 1
            @log.turn_started(@steps_taken)
            reply = @log.model_call do
              Cosmos::Llm::Instrumentation.with_context(turn: @steps_taken) { under_token { @chat.generate(&@on_chunk) } }
            end
            read_text(reply)
            finish_text_turn(reply.text.to_s) if reply.tool_calls.empty?
            reply
          rescue Cosmos::Llm::CancelledError
            interrupted
            last = @chat.messages.last
            last if last&.cancelled?
          end

          # Runs the open calls of the last reply (approvals first), adds
          # their results, and checks the guards in order: an abort, a
          # finished session or a halting tool, the loop guard, the budget,
          # then the step cap. Does nothing when no calls are open.
          #
          # @return [Array<Outcome>] one per call, in order
          def run_tools
            calls = open_calls
            return [] if calls.empty?

            @log.calls_ready(calls)
            outcomes, aborted = Cosmos::Llm::CancelToken.with_current(@cancel) { run_calls(calls) }
            @log.tool_results(calls, outcomes)
            add_results(calls, outcomes, aborted)
            @interrupted ? interrupted : after_tools(calls, outcomes, aborted)
            outcomes
          end

          # The next move: {#run_tools} when calls are open, else
          # {#generate} while turns are left.
          #
          # @return [Cosmos::Llm::Message, Array<Outcome>, nil] what the move
          #   returned, or nil when the run is done or out of turns
          def step
            return nil if done?
            return run_tools unless open_calls.empty?
            return nil if @steps_taken >= @max_steps

            generate
          end

          # Steps until the run ends.
          #
          # @return [Hash] {#result}
          def complete
            nil while step
            result
          end

          # The run so far: +{ text:, steps_taken:, reason:, usage:,
          # messages:, loop_detections:, chat:, halted: }+ (see {Loop.run}).
          #
          # @return [Hash]
          def result
            { text: @last_text, steps_taken: @steps_taken, reason: @reason || :finished, usage: @chat.usage,
              messages: history, loop_detections: @detections, chat: @chat, halted: @halted }
          end

          # @api private
          def self.registry_of(tools)
            return tools if tools.is_a?(Registry)

            Array(tools).each_with_object(Registry.new) { |tool, registry| registry.register(tool) }
          end

          private

          def read_text(reply)
            text = reply.text.to_s
            @last_text = text unless text.empty?
            @log.text(text)
          end

          # Runs a chat verb under the run's token, which is not left on the
          # chat: the chat in {#result} can be continued after the run.
          def under_token
            return yield unless @cancel

            @chat.with_cancel_token(@cancel)
            yield
          ensure
            @chat.with_cancel_token(nil) if @cancel
          end

          # Ends the run after a cancel of its token (Rust
          # +StopReason::Interrupted+).
          def interrupted
            @log.turn_finished(@steps_taken, :interrupted)
            @reason = :interrupted
          end

          def finish_text_turn(text)
            @on_event&.call(:text, text)
            @log.turn_finished(@steps_taken, :end_turn)
            @reason = :finished
          end

          # The checks after a tool turn. A tool that called +finish!+ (or
          # halted) ends the run here rather than at the next model turn, so
          # a +done+ call does not cost an extra request.
          def after_tools(calls, outcomes, aborted)
            warnings, halt = watch_loop(calls, outcomes.map(&:failed?))
            @detections.concat(warnings)
            @detections << halt if halt
            stop = stop_reason(aborted, halt)
            report_loop(warnings, stop == :loop_detected ? halt : nil)
            @log.turn_finished(@steps_taken, stop || (@steps_taken >= @max_steps ? :steps : :tool_use))
            return @reason = stop if stop

            @chat.add_message(reminder(warnings)) unless warnings.empty?
            @reason = :steps if @steps_taken >= @max_steps
          end

          def stop_reason(aborted, halt)
            if aborted then :aborted
            elsif @session&.finished? || @halted then :finished
            elsif halt then :loop_detected
            elsif @budget && !within_budget? then :budget
            end
          end

          def report_loop(warnings, halt)
            warnings.each do |d|
              @on_event&.call(:loop_warned, d.to_h)
              @log.loop_event('loop_warned', d)
            end
            return unless halt

            @on_event&.call(:loop_halted, halt.to_h)
            @log.loop_event('loop_halted', halt)
          end

          # The chat a run talks through. Tools go in as schemas only, so
          # the chat offers them and leaves every call to the run.
          def new_chat(client, system)
            unless client.respond_to?(:reply)
              raise ArgumentError, "Loop.run needs a Cosmos::Llm::Client, got #{client.class}"
            end

            chat = Cosmos::Llm::Chat.new(client: client, max_steps: 1)
            chat.with_tools(*@registry.all.map { |tool| Cosmos::Llm::ToolSchema.normalize(tool) })
            system ? chat.with_instructions(system) : chat
          end

          # The open calls of the last reply, in order.
          def open_calls
            @chat.pending_tool_calls.map do |block|
              ToolCall.new(id: block.id, name: block.name.to_s.to_sym, input: block.input || {},
                           provider_id: block.provider_id)
            end
          end

          # Feeds one turn's calls to the guard. Returns the warnings and
          # the first halt, if any.
          def watch_loop(calls, failed)
            warnings = []
            halt = nil
            calls.zip(failed).each do |call, call_failed|
              effect = @registry.get(call.name)&.call_effect(call.input) || :unknown
              detection = @guard.observe(CallObservation.of(call.name, call.input, effect: effect,
                                                                                   failed: call_failed))
              next unless detection

              detection.halt? ? (halt ||= detection) : warnings << detection
            end
            [warnings, halt]
          end

          # One +:tool+ message per result, answering its call by id, with
          # the outcome's blocks and its +is_error+. A halting call's result,
          # and every result of an aborted turn, records that it ended the
          # turn, so the chat reads as halted or aborted.
          def add_results(calls, outcomes, aborted)
            calls.zip(outcomes) do |call, outcome|
              message = Cosmos::Llm::ChatInput.tool_result(call, outcome.content, is_error: outcome.is_error,
                                                                                  turn_end: turn_end(call, aborted))
              @chat.add_message(message)
            end
          end

          def turn_end(call, aborted)
            return Cosmos::Llm::ChatCancel::TURN_CANCELLED if @interrupted
            return Cosmos::Llm::ChatInput::TURN_ABORTED if aborted
            return Cosmos::Llm::ChatInput::HALTED if @halted_ids&.include?(call.id)

            nil
          end

          # Tells the model it is looping: a user message after the turn's
          # tool results.
          def reminder(warnings)
            Cosmos::Llm::Message.user("<system-reminder>\n#{warnings.map(&:reminder).join("\n")}\n</system-reminder>")
          end

          # The history as the model saw it: the system message, when there
          # is one, then the chat's messages.
          def history
            prompt = @chat.system_prompt
            prompt ? [Cosmos::Llm::Message.system(prompt), *@chat.messages] : @chat.messages
          end

          def registry_dispatch(call)
            tool = @registry.get(call.name)
            raise ToolNotFoundError, "No tool registered for '#{call.name}'" unless tool

            tool.call_outcome(call.input, call)
          end

          def within_budget?
            @budget.lambda? && @budget.arity == 1 ? @budget.call(@chat.usage) : @budget.call(@chat.usage, @steps_taken)
          end

          # Runs each call the approvals allow under {Tool.with_call}, so
          # the tool can report progress, and returns an {Outcome} per call,
          # in order, and whether a call was aborted. Once the run's token
          # is cancelled, the calls left answer {INTERRUPTED} unrun.
          def run_calls(calls)
            aborted = false
            outcomes = calls.map do |call|
              @interrupted ||= @cancel&.cancelled?
              next Outcome.error('error' => INTERRUPTED) if @interrupted

              decision = aborted ? Decision.abort : @approvals.decide(call)
              aborted ||= decision.type == :abort
              outcome = decision.allowed? ? run_call(call) : refusal(decision)
              @on_event&.call(:tool, { name: call.name, input: call.input, result: outcome.text,
                                       is_error: outcome.is_error, content: outcome.content })
              outcome
            end
            [outcomes, aborted]
          end

          # Whatever the dispatch returns goes through {Outcome.from}; an
          # exception it raises becomes a structured error outcome the model
          # can read. A {Halt} is unwrapped and remembered. Usage a
          # subagent reports is charged to the chat.
          def run_call(call)
            value = Cosmos::Llm::InheritedUsage.charging(@chat) do
              Tool.with_call(call, on_progress: method(:progress)) { @dispatch.call(call) }
            end
            return Outcome.error('error' => "#{call.name} returned a task; #{CANNOT_WAIT}") if value.is_a?(Task)
            return halted(call, Outcome.from(value.content)) if value.is_a?(Halt)

            Outcome.from(value)
          rescue ToolNotFoundError
            raise
          rescue InputRequiredError => e
            Outcome.error('error' => "#{call.name} asked \"#{e.request.prompt}\"; #{CANNOT_WAIT}")
          rescue Cosmos::Llm::CancelledError
            @interrupted = true
            Outcome.error('error' => INTERRUPTED)
          rescue StandardError => e
            Outcome.raised(e.is_a?(ExecutionError) && e.cause ? e.cause : e)
          end

          def refusal(decision)
            text = case decision.type
                   when :abort then Cosmos::Llm::ChatInput::ABORTED
                   else decision.reason ? "Denied: #{decision.reason}" : 'Denied by the approver.'
                   end
            Outcome.error('error' => text)
          end

          def halted(call, outcome)
            (@halted_ids ||= []) << call.id
            @halted ||= outcome.text
            outcome
          end

          def progress(progress)
            @on_event&.call(:tool_progress, progress.to_h.transform_keys(&:to_sym))
            @log.tool_progress(progress)
          end
        end
      end
    end
  end
end
