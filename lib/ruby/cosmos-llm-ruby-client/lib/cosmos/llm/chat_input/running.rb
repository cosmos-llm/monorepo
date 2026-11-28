# frozen_string_literal: true

module Cosmos
  module Llm
    module ChatInput
      # What an aborted call answers.
      ABORTED = 'Aborted by the user.'
      # What the other open calls of an aborted turn answer.
      NOT_RUN = 'Not run: the user aborted this turn.'
      # What a single-use call answers when it changed after its approval.
      CHANGED_AFTER_APPROVAL = 'Not run: this call changed after it was approved, so the approval does not ' \
                               'apply to it. Make the call again to ask for a new approval.'
      # Where a tool result records that it ended the turn.
      TURN_END = :turn_end
      # {TURN_END} of a result whose tool returned a {ToolHalt}.
      HALTED = 'halted'
      # {TURN_END} of the results of an aborted turn.
      TURN_ABORTED = 'aborted'

      # What a call past the call cap answers.
      CAPPED = 'This call was not run: one reply may make at most %<cap>d tool calls. ' \
               'Go a few calls at a time.'

      # Collects the usage subagents report from calls on worker threads
      # ({InheritedUsage.charging} takes it as the chat), so it is added to
      # the chat on the caller's thread, in one place.
      #
      # @api private
      class UsageBuffer
        def initialize
          @lock = Mutex.new
          @entries = []
        end

        # @param usage [Usage]
        # @param source [String]
        def add_inherited_usage(usage, source:) = @lock.synchronize { @entries << [usage, source] }

        # Charges +chat+ with everything collected.
        #
        # @param chat [#add_inherited_usage]
        def charge(chat) = @entries.each { |usage, source| chat.add_inherited_usage(usage, source: source) }
      end

      # How a {Chat} runs the open calls of its last turn: each one its
      # decision allows, a denial for each one denied, and nothing for one
      # that waits.
      #
      # Every decision is read first, one call at a time and on the
      # caller's thread; only then do the calls that may run run, on a
      # {ToolPool} when {ChatToolOptions#with_tool_options} asks for
      # concurrency. Results, pauses and denials are recorded afterwards in
      # call order, so the transcript is the same with or without threads.
      #
      # @api private
      module Running
        private

        # Runs what the open calls allow. Returns +:aborted+ when a call was
        # aborted (the turn ends), else nil.
        def run_open_calls
          gate = input_gate
          calls = each_open_call.map { |call, state| [call, state, gate.decision(call, state)] }
          if calls.any? { |*, decision| decision&.type == :abort }
            abort_turn(calls)
            answer_capped_calls
            return :aborted
          end

          run_decided(calls, gate)
          answer_capped_calls
          nil
        end

        # Runs the calls whose decision lets them run, then records every
        # call in order. A single-use approval is checked against its call
        # once more first; a call that changed since is not run. The run's
        # {CancelToken} is checked before each call starts, on whichever
        # thread runs it; after a cancel, the calls that finished keep their
        # results and the cancel is raised, and {ChatCancel} closes the
        # rest. Usage a subagent reports from a call ({InheritedUsage}) is
        # charged on the caller's thread afterwards.
        def run_decided(calls, gate)
          runs = calls.filter_map { |call, state, decision| [call, state] if runs_now?(call, state, decision, gate) }
          usage = UsageBuffer.new
          done = run_concurrently(runs) { |call, state| guarded_call(call, state, usage) }
          usage.charge(self)
          calls.each { |call, state, decision| settle_call(call, state, decision, done[call.id]) }
          raise_cancel(done.values)
        end

        def runs_now?(call, state, decision, gate)
          decision&.allowed? && !CallState.unanswered(state) && !gate.changed_since_approval?(call, state)
        end

        # Runs one call unless the run was cancelled first. Returns its
        # outcome ({#execute_call}), or +[:cancelled, started, error]+.
        def guarded_call(call, state, usage)
          started = false
          CancelToken.check!
          started = true
          InheritedUsage.charging(usage) { execute_call(call, state) }
        rescue CancelledError => e
          [:cancelled, started, e]
        end

        # Records what became of one call, by its decision: its outcome when
        # it ran, a denial, a refusal when it changed after a single-use
        # approval (no outcome), or nothing while it waits. A call the cancel
        # stopped is left for {ChatCancel}, which knows from +@running_call+
        # whether it had started.
        def settle_call(call, state, decision, outcome)
          return if decision.nil? || CallState.unanswered(state)
          return add_result(call, denial(decision), :denied) unless decision.allowed?
          return add_result(call, CHANGED_AFTER_APPROVAL, :denied) if outcome.nil?
          return record_outcome(call, outcome) unless outcome.first == :cancelled

          (@running_call = Array(@running_call)) << call.id if outcome[1]
        end

        # Raises the cancel a call saw, or one that came while the calls ran
        # (a call waiting on a person is then closed by {ChatCancel} too).
        def raise_cancel(outcomes)
          cancelled = outcomes.find { |outcome| outcome&.first == :cancelled }
          return unless cancelled || CancelToken.current&.cancelled?

          @cancel_stage = :tools
          cancelled ? raise(cancelled[2]) : CancelToken.check!
        end

        # Answers the calls past the call cap (they come last in the reply,
        # so their results do too), and sends one +tool_calls_capped+ event
        # for the reply.
        def answer_capped_calls
          capped = capped_open_calls
          return if capped.empty?

          cap = settings.tool_calls
          capped.each { |call| add_result(call, format(CAPPED, cap: cap), :capped) }
          Instrumentation::ToolCallsCappedEvent.emit(requested: cap + capped.size, allowed: cap, provider: provider,
                                                     model: model)
        end

        def abort_turn(calls)
          calls.each do |call, _, decision|
            add_result(call, decision&.type == :abort ? ABORTED : NOT_RUN, :aborted, turn_end: TURN_ABORTED)
          end
        end

        def denial(decision) = decision.reason ? "Denied by the user: #{decision.reason}" : 'Denied by the user.'

        # Runs (or resumes) one call; safe on a worker thread, since it
        # changes nothing on the chat. A call that finishes sends a
        # +tool_call+ event; one that pauses on a task or a question sends
        # none yet.
        #
        # @return [Array] +[:done, content, failure, kind]+ or
        #   +[:paused, kind, value]+
        def execute_call(call, state)
          catch(:paused) do
            content, failure, kind = Instrumentation.tool_call(call) do
              kind, *rest = run_asking(call, state)
              %i[result halt].include?(kind) ? [*rest, kind] : throw(:paused, [:paused, kind, rest.first])
            end
            [:done, content, failure, kind]
          end
        end

        # Adds a finished call's result (marked when the tool halted), or
        # records what a paused one waits on.
        def record_outcome(call, outcome)
          status, *rest = outcome
          if status == :done
            content, failure, kind = rest
            record_result(call, content, failure, turn_end: (HALTED if kind == :halt))
          else
            record_pause(call, *rest)
          end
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
          handler = tool_handlers.fetch(call.name.to_s)
          task ? ToolRun.resume(handler, task, call) : ToolRun.call(handler, call)
        end

        # A call answered without running it (+failure+ is +:denied+,
        # +:aborted+, +:capped+ or +:cancelled+) still sends a +tool_call+
        # event.
        def add_result(call, content, failure, turn_end: nil)
          content, failure = Instrumentation.tool_call(call) { [content, failure] }
          record_result(call, content, failure, turn_end: turn_end)
        end

        # The result message; +failure+ is nil on success, else the
        # exception raised or a symbol (+:tool_error+, +:denied+, +:aborted+,
        # +:capped+).
        # +turn_end+ (+"halted"+ or +"aborted"+) goes in its +meta+.
        def record_result(call, content, failure, turn_end: nil)
          add_message(ChatInput.tool_result(call, content, is_error: !failure.nil?, turn_end: turn_end))
        end
      end
    end
  end
end
