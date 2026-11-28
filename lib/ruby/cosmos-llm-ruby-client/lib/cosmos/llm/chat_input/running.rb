# frozen_string_literal: true

module Cosmos
  module Llm
    module ChatInput
      # What an aborted call answers.
      ABORTED = 'Aborted by the user.'
      # What the other open calls of an aborted turn answer.
      NOT_RUN = 'Not run: the user aborted this turn.'

      # How a {Chat} runs the open calls of its last turn: each one its
      # decision allows, a denial for each one denied, and nothing for one
      # that waits.
      #
      # @api private
      module Running
        private

        # Runs what the open calls allow. Returns +:aborted+ when a call was
        # aborted (the turn ends), else nil.
        def run_open_calls
          gate = input_gate
          calls = each_open_call.map { |call, state| [call, state, gate.decision(call, state)] }
          return abort_turn(calls) if calls.any? { |*, decision| decision&.type == :abort }

          calls.each { |call, state, decision| settle_call(call, state, decision) }
          nil
        end

        # Runs, denies or leaves one call, by its decision.
        def settle_call(call, state, decision)
          return if decision.nil? || CallState.unanswered(state)

          decision.allowed? ? run_open_call(call, state) : add_result(call, denial(decision), :denied)
        end

        def abort_turn(calls)
          calls.each { |call, _, decision| add_result(call, decision&.type == :abort ? ABORTED : NOT_RUN, :aborted) }
          :aborted
        end

        def denial(decision) = decision.reason ? "Denied by the user: #{decision.reason}" : 'Denied by the user.'

        # Runs (or resumes) one call. A call that finishes sends a
        # +tool_call+ event and gets its result; one that pauses on a task or
        # a question records it and sends no event yet.
        def run_open_call(call, state)
          paused = catch(:paused) do
            content, failure = Instrumentation.tool_call(call) do
              kind, *rest = run_asking(call, state)
              kind == :result ? rest : throw(:paused, [kind, rest.first])
            end
            return record_result(call, content, failure)
          end
          record_pause(call, *paused)
        end

        def run_asking(call, state)
          HumanInput.asking(call.id, questions: CallState.questions(state), answers: CallState.answers(state)) do
            run_or_resume(call, CallState.task(state))
          end
        end

        def record_pause(call, kind, value)
          case kind
          when :task then update_call_state(call.id) { |s| s['task'] = value.to_h }
          else update_call_state(call.id) { |s| CallState.record_questions(s, value) }
          end
        end

        def run_or_resume(call, task)
          handler = @handlers.fetch(call.name.to_s)
          task ? ToolRun.resume(handler, task, call) : ToolRun.call(handler, call)
        end

        # A call answered without running it (+failure+ is +:denied+ or
        # +:aborted+) still sends a +tool_call+ event.
        def add_result(call, content, failure)
          content, failure = Instrumentation.tool_call(call) { [content, failure] }
          record_result(call, content, failure)
        end

        # The result message; +failure+ is nil on success, else the
        # exception raised or a symbol (+:tool_error+, +:denied+, +:aborted+).
        def record_result(call, content, failure)
          add_message(Message.tool_result(call.id, content, is_error: !failure.nil?, name: call.name.to_s))
        end
      end
    end
  end
end
