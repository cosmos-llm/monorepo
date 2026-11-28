# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      module Loop
        # Collects the usage subagents report while a turn's calls run,
        # by call, from any thread.
        # @api private
        class InheritedBuffer
          # What {Cosmos::Llm::InheritedUsage.charging} charges for one call.
          Sink = Struct.new(:buffer, :call) do
            def add_inherited_usage(usage, source:) = buffer.add(call, usage, source)
          end

          def initialize
            @lock = Mutex.new
            @entries = []
          end

          def for(call) = Sink.new(self, call)

          def add(call, usage, source) = @lock.synchronize { @entries << [call, usage, source] }

          # +[call, usage, source]+ triples, in the order of +calls+.
          def entries(calls) = @lock.synchronize { @entries.sort_by.with_index { |(c, *), i| [calls.index(c), i] } }
        end
        private_constant :InheritedBuffer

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

          # @return [Integer] model turns taken in the current attempt
          #   (all of them, without +run_retry:+)
          attr_reader :steps_taken

          # @return [Cosmos::Llm::CancelToken, nil] the run's cancel token
          attr_reader :cancel

          # @return [Symbol, nil] why the run ended (see {Loop}), nil while
          #   it runs
          attr_reader :reason

          # @api private
          # @see Loop.start
          def initialize(client:, tools:, user:, system:, max_steps:, options:, &dispatch)
            @registry = Run.registry_of(tools)
            @dispatch = dispatch || ->(call) { registry_dispatch(call) }
            @done_marker = Loop.done_marker(options[:done_marker])
            @chat = new_chat(client, marked(system))
            @chat.add_message(Cosmos::Llm::Message.user(user))
            @max_steps = max_steps
            @session, @budget, @on_event, @cancel = options.values_at(:session, :budget, :on_event, :cancel)
            setup_deadlines(options)
            @on_chunk = options[:stream] ? ->(chunk) { streamed(chunk) } : nil
            @client = client
            @guard = LoopGuard.new(options[:loop_guard])
            @role_guard = Loop.role_guard(options[:role_guard])
            @timeline = options[:timeline] || RunTimeline::Recorder.new
            @log = EventLog.new(options[:events], timeline: @timeline)
            @approvals = LoopApprovals.new(options[:approver], @registry, log: @log)
            apply_tool_options(options[:tool_options] || {})
            @chat.with_context_budget(options[:context_budget]) if options[:context_budget]
            @lock = Mutex.new
            @questions = LoopQuestions.new(options[:human_input], default_id: @chat.id,
                                                                  emit: ->(e) { @lock.synchronize { @log.input(e) } })
            @steps_taken = 0
            @steps_before = 0
            @ledger = UsageLedger.new
            @last_text = ''
            @detections = []
            @halted = nil
            setup_verdict(options)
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
          # The reply goes through the output filters first (+role_guard:+):
          # the history keeps it as they let it through, and a tripped
          # guard in +:abort+ mode ends the run with +:output_rejected+,
          # its tool calls not run.
          #
          # @return [Cosmos::Llm::Message, nil] the reply (nil when a cancel
          #   or the role guard left nothing)
          # @raise [Cosmos::Llm::HistoryError] while the last turn's calls
          #   have no results ({#run_tools} first)
          def generate
            @steps_taken += 1
            @log.turn_started(@steps_taken)
            hit = step_expired
            return time_out(hit) if hit

            @output = OutputFilter.for(@role_guard, @done_marker)
            reply = @log.model_call do
              Cosmos::Llm::Instrumentation.with_context(turn: @steps_taken) do
                under_token { listening { @chat.generate(&@on_chunk) } }
              end
            end
            record_request(reply)
            screened(reply)
          rescue Cosmos::Llm::CancelledError
            cancelled_turn
          ensure
            seal_if_done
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
            @finished_ids = []
            # The client's context is current while the tools run, so a
            # subagent or client a tool builds is made for the same tenant.
            outcomes, aborted = @chat.context.use do
              Cosmos::Llm::CancelToken.with_current(@token) { watched { run_calls(calls) } }
            end
            @log.tool_results(calls, outcomes, @finished_ids)
            add_results(calls, outcomes, aborted)
            ran = calls.size - capped_count(calls)
            if @interrupted || deadline_hit then interrupted
            elsif @pending_input && !aborted then awaiting_input
            else after_tools(calls.first(ran), outcomes.first(ran), aborted)
            end
            outcomes
          ensure
            seal_if_done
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
          # messages:, loop_detections:, chat:, halted:, ledger:,
          # finish_reason:, verdict:, deadline:, timeline:, pending_input: }+
          # (see {Loop.run}).
          #
          # @return [Hash]
          def result
            { text: @last_text, steps_taken: total_steps, reason: @reason || :finished, usage: @chat.usage,
              messages: history, loop_detections: @detections, chat: @chat, halted: @halted, ledger: ledger,
              finish_reason: @final[:finish_reason], verdict: verdict, deadline: @deadline, timeline: timeline,
              pending_input: @pending_input }
          end

          # The run's lifecycle marks and phases: sealed once the run is
          # done (or {Loop.run} raised), the run so far before that.
          #
          # @return [RunTimeline]
          def timeline = @timeline.timeline

          # Runs the block; when it raises, seals the timeline first (a
          # +timeline+ event after the +error+), as a Rust run does.
          #
          # @api private
          def finishing
            yield
          rescue StandardError
            finish_timeline
            raise
          end

          # Each request of the run ({UsageLedger}): the requests the run
          # made, then those its tools' subagents reported, marked
          # inherited; closed against the chat's own usage
          # ({Cosmos::Llm::Chat#own_usage}) and the turns taken.
          #
          # @return [UsageLedger]
          def ledger = @ledger.close(TokenUsage.from_usage(@chat.own_usage, steps: total_steps))

          # Starts an attempt for {RunRetry}: the turn count starts again
          # from 1 (so {Tool.classify_run} reads a new attempt, and
          # +max_steps+ caps each attempt, as in Rust), while {#result}
          # counts every turn.
          #
          # @api private
          # @return [Integer] the number of messages the attempt starts from
          def begin_attempt
            @steps_before += @steps_taken
            @steps_taken = 0
            @reason = nil
            @verdict = nil
            @interrupted = nil
            @awaiting = @pending_input = nil
            @chat.messages.size
          end

          # Undoes an attempt: the chat goes back to its first +size+
          # messages; its usage keeps what was spent.
          #
          # @api private
          # @param size [Integer] from {#begin_attempt}
          # @return [void]
          def rewind(size)
            @chat.rewind_to(size)
          end

          # Prepares a resumed attempt: every open call gets an error result
          # saying its outcome is unknown ({LOST_RESULT_TEXT}), and +message+
          # is added as a user turn unless the last one already says it.
          #
          # @api private
          # @param message [String]
          # @return [void]
          def resume(message)
            @chat.pending_tool_calls.each { |call| @chat.add_tool_result(call.id, LOST_RESULT_TEXT, is_error: true) }
            last = @chat.messages.last
            repeated = last && last.role == :user && !last.tool_result? && last.text == message
            @chat.add_message(Cosmos::Llm::Message.user(message)) unless repeated
          end

          # Records a {RetryDecision}: a +retry_decided+ event and an
          # +on_event+ +:retry_decided+.
          #
          # @api private
          def retry_decided(attempt, decision)
            @log.retry_decided(attempt, decision)
            @on_event&.call(:retry_decided, { attempt: attempt, decision: decision })
          end

          # The {CallTraits} of a call to +name+ with +input+, from the
          # registry; defaults for a tool it does not hold.
          #
          # @api private
          # @return [CallTraits]
          def call_traits(name, input) = CallTraits.of(@registry.get(name.to_s.to_sym), input)

          # The client's transport retry policy, when it has one.
          #
          # @api private
          # @return [Cosmos::Llm::Transport::RetryPolicy, nil]
          def transport_policy
            provider = @client.respond_to?(:provider) ? @client.provider : nil
            provider.respond_to?(:transport) ? provider.transport.retry_policy : nil
          end

          # Options {Loop.start} takes in +tool_options:+.
          TOOL_OPTIONS = %i[choice calls concurrency workers].freeze

          # @api private
          def self.registry_of(tools)
            return tools if tools.is_a?(Registry)

            Array(tools).each_with_object(Registry.new) { |tool, registry| registry.register(tool) }
          end

          private

          # +choice:+ and +calls:+ go to the chat (the request lowers them);
          # +concurrency:+ and +workers:+ are how {#run_tools} runs a turn.
          def apply_tool_options(options)
            unknown = options.keys - TOOL_OPTIONS
            if unknown.any?
              raise ArgumentError,
                    "unknown tool option #{unknown.first.inspect} (#{TOOL_OPTIONS.join(', ')})"
            end

            @chat.with_tool_options(**options.slice(:choice, :calls))
            @concurrency = Cosmos::Llm::ToolPool.mode(options[:concurrency])
            @workers = Cosmos::Llm::ToolPool.workers(options[:workers])
          end

          # A streamed reply's deltas were logged chunk by chunk.
          def read_text(reply)
            text = reply&.text.to_s
            @last_text = text unless text.empty?
            return if @on_chunk || reply.nil?

            reply.content.each { |block| @log.thinking(block.text) if block.is_a?(Cosmos::Llm::Block::Thinking) }
            @log.text(text)
          end

          # Each streamed chunk goes through the output filters; one they
          # emptied is not passed on.
          def streamed(chunk)
            heard
            out = @output ? @output.push(chunk) : chunk
            report_chunk(out) if chunk.empty? || !out.empty?
          end

          def report_chunk(chunk)
            @log.chunk(chunk)
            report_filtered(chunk)
            @on_event&.call(:delta, chunk)
          end

          # What the filters found in a chunk: markers, a warning.
          def report_filtered(chunk)
            chunk.markers.each do |marker|
              @log.marker(marker)
              @on_event&.call(:marker, marker)
            end
            return unless chunk.warning

            @log.stream_warning(chunk.warning)
            @on_event&.call(:stream_warning, chunk.warning)
          end

          # The reply as the output filters let it through, read and
          # checked: the turn ends here when it calls no tools, or when the
          # role guard rejected it.
          def screened(reply)
            reply = filter_reply(reply)
            record_final(reply, reply.meta[:finish_reason])
            read_text(reply)
            return rejected if @output&.tripped? && @role_guard == :abort

            @log.calls_started(reply.tool_calls)
            finish_text_turn(reply.text.to_s) if reply.tool_calls.empty?
            reply
          end

          # Runs the filters over the rest of the reply (all of it, when it
          # did not stream) and puts what they let through in the chat.
          def filter_reply(reply)
            return reply unless @output

            if @on_chunk
              tail = @output.finish
              report_chunk(tail) if tail
            else
              @output.whole(reply.text).each { |chunk| report_filtered(chunk) }
            end
            return reply unless @output.changed?(reply)

            replace_last(@output.rebuild(reply, text_only: @output.tripped? && @role_guard == :abort))
          end

          # Replaces the chat's last message (the reply) with +message+, or
          # drops it when +message+ is nil.
          def replace_last(message)
            @chat.rewind_to(@chat.messages.size - 1)
            @chat.add_message(message) if message
            message
          end

          # Ends the run after the role guard rejected a reply (Rust
          # +StopReason::OutputRejected+); the text before the fake line is
          # kept.
          def rejected
            @log.turn_finished(@steps_taken, :output_rejected)
            last = @chat.messages.last
            stop!(:output_rejected)
            last if last&.role == :assistant
          end

          # A cancel during the turn. The text kept from a cancelled stream
          # is what the filters had let through, the held tail left out.
          def cancelled_turn
            last = @chat.messages.last
            last = nil unless last&.cancelled?
            last = replace_last(@output.rebuild(last, text_only: true)) if last && @output
            record_final(last, nil)
            @last_text = last.text if last
            interrupted
            last
          end

          def total_steps = @steps_before + @steps_taken

          def seal_if_done
            finish_timeline if done?
          end

          # Seals the timeline once: the +timeline+ event, then the
          # instrumentation event.
          def finish_timeline
            return if @timeline.respond_to?(:sealed?) && @timeline.sealed?

            sealed = @timeline.finish
            @log.timeline(sealed)
            Cosmos::Llm::Instrumentation::TimelineEvent.emit(sealed)
          end

          # One ledger entry per reply, under the provider's response id
          # when the reply carries the body, else the turn.
          def record_request(reply)
            raw = reply.meta[:raw]
            id = raw.is_a?(Hash) ? (raw['id'] || raw[:id]) : nil
            @ledger = @ledger.record(id&.to_s, @steps_taken, reply.meta[:usage])
          end

          # Runs a chat verb under the run's token, which is not left on the
          # chat: the chat in {#result} can be continued after the run.
          def under_token
            return yield unless @token

            @chat.with_cancel_token(@token)
            yield
          ensure
            @chat.with_cancel_token(nil) if @token
          end

          # Ends the run after a cancel of its token (Rust
          # +StopReason::Interrupted+), or a deadline.
          def interrupted
            hit = @deadline_clock&.hit
            return time_out(hit) if hit

            @log.turn_finished(@steps_taken, :interrupted)
            stop!(:interrupted)
          end

          # Ends the run on a question nobody in it can answer
          # ({LoopQuestions}). The turn reads as interrupted, as the Rust
          # +exec+ mode interrupts the core to stop for input.
          def awaiting_input
            @log.turn_finished(@steps_taken, :interrupted)
            stop!(:awaiting_input)
          end

          def finish_text_turn(text)
            @on_event&.call(:text, text)
            @log.turn_finished(@steps_taken, :end_turn)
            stop!(:finished)
          end

          # The checks after a tool turn. A tool that called +finish!+ (or
          # halted) ends the run here rather than at the next model turn, so
          # a +done+ call does not cost an extra request.
          def after_tools(calls, outcomes, aborted)
            note_writes(calls, outcomes)
            warnings, halt = watch_loop(calls, outcomes.map(&:failed?))
            @detections.concat(warnings)
            @detections << halt if halt
            stop = stop_reason(aborted, halt)
            report_loop(warnings, stop == :loop_detected ? halt : nil)
            @log.turn_finished(@steps_taken, stop || (@steps_taken >= @max_steps ? :steps : :tool_use))
            return stop!(stop) if stop

            @chat.add_message(reminder(warnings)) unless warnings.empty?
            stop!(:steps) if @steps_taken >= @max_steps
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
            @budget.lambda? && @budget.arity == 1 ? @budget.call(@chat.usage) : @budget.call(@chat.usage, total_steps)
          end

          # Asks the approvals about each call, one at a time and in order
          # (an abort answers the rest), then runs the calls they allow
          # under {Tool.with_call}, so the tool can report progress: one
          # after another, or on a +Cosmos::Llm::ToolPool+ with
          # +concurrency:+. Calls past the call cap are not run or asked
          # about. Once the run's token is cancelled, the calls that have not
          # started answer {INTERRUPTED} unrun. Returns an {Outcome} per
          # call, in order, and whether a call was aborted.
          def run_calls(calls)
            allowed = calls.first(calls.size - capped_count(calls))
            decisions, aborted = decide(allowed)
            outcomes = run_allowed(allowed, decisions) + capped_outcomes(calls, allowed.size)
            calls.zip(outcomes) do |call, outcome|
              @on_event&.call(:tool, { name: call.name, input: call.input, result: outcome.text,
                                       is_error: outcome.is_error, content: outcome.content })
            end
            [outcomes, aborted]
          end

          # A decision per call; nil for a call the cancel reached first.
          def decide(calls)
            aborted = false
            decisions = calls.map do |call|
              next nil if @interrupted ||= @token&.cancelled?

              decision = aborted ? Decision.abort : @approvals.decide(call)
              aborted ||= decision.type == :abort
              decision
            end
            [decisions, aborted]
          end

          def run_allowed(calls, decisions)
            runnable = calls.zip(decisions).select { |_, decision| decision&.allowed? }.map(&:first)
            usage = InheritedBuffer.new
            ran = Cosmos::Llm::ToolPool.map(runnable, concurrency: @concurrency, workers: @workers,
                                                      exclusive: ->(call) { exclusive?(call) }) do |call|
              guarded_call(call, usage.for(call))
            end
            charge_inherited(usage.entries(runnable))
            results = runnable.zip(ran).to_h
            calls.zip(decisions).map { |call, decision| settle(call, decision, results[call]) }
          end

          # Runs one call unless the run's token was cancelled first, or an
          # earlier call stopped the run for input.
          def guarded_call(call, usage)
            return [Outcome.error('error' => cut_short_text), :interrupted] if @token&.cancelled?
            return [Outcome.error('error' => NOT_RUN_AWAITING), nil] if @awaiting

            @lock.synchronize { @log.tool_started(call) }
            result = Cosmos::Llm::InheritedUsage.charging(usage) { run_call(call) }
            @lock.synchronize do
              @log.tool_finished(call, result.first)
              @finished_ids << call.id
            end
            result
          end

          # Usage subagents reported for the turn's calls: charged to the
          # chat ({Cosmos::Llm::InheritedUsage}) and kept in the ledger as
          # inherited entries named +"<call id>/<source>"+, in call order.
          def charge_inherited(entries)
            entries.each do |call, spent, source|
              @chat.add_inherited_usage(spent, source: source)
              @ledger = @ledger.record_inherited("#{call.id}/#{source}", @steps_taken, spent)
            end
          end

          def exclusive?(call)
            tool = @registry.get(call.name)
            tool.respond_to?(:exclusive?) && tool.exclusive?
          end

          # Calls past the chat's call cap (+calls:+), counted from the end.
          def capped_count(calls)
            cap = @chat.settings.tool_calls
            cap ? [calls.size - cap, 0].max : 0
          end

          def capped_outcomes(calls, allowed)
            return [] if calls.size == allowed

            Cosmos::Llm::Instrumentation::ToolCallsCappedEvent.emit(requested: calls.size, allowed: allowed,
                                                                    provider: @chat.provider, model: @chat.model)
            @on_event&.call(:tool_calls_capped, { requested: calls.size, allowed: allowed })
            text = format(Cosmos::Llm::ChatInput::CAPPED, cap: allowed)
            Array.new(calls.size - allowed) { Outcome.error('error' => text) }
          end

          # Whatever the dispatch returns goes through {Outcome.from}; an
          # exception it raises becomes a structured error outcome the model
          # can read. A {Halt} is unwrapped. Runs on a worker thread under
          # +concurrency:+, so it changes nothing on the run.
          #
          # A question goes to {LoopQuestions} ({Cosmos::Llm::HumanInput.asking});
          # one it cannot settle stops the run for input.
          #
          # @return [Array(Outcome, Symbol, nil)] the outcome, and +:halted+,
          #   +:interrupted+ or +:awaiting+ when the tool halted, stopped for
          #   a cancel or waits on a question
          def run_call(call)
            value = Tool.with_call(call, on_progress: method(:progress)) do
              Cosmos::Llm::HumanInput.asking(call.id, resolver: @questions) { @dispatch.call(call) }
            end
            return [Outcome.error('error' => "#{call.name} returned a task; #{CANNOT_WAIT}"), nil] if value.is_a?(Task)
            return [Outcome.from(value.content), :halted] if value.is_a?(Halt)

            [Outcome.from(value), nil]
          rescue ToolNotFoundError
            raise
          rescue InputRequiredError => e
            await(call, e.request)
          rescue Cosmos::Llm::CancelledError
            [Outcome.error('error' => cut_short_text), :interrupted]
          rescue StandardError => e
            [Outcome.raised(e.is_a?(ExecutionError) && e.cause ? e.cause : e), nil]
          end

          # The call stops the run for +request+; the turn's calls that have
          # not started are not run.
          def await(call, request)
            @questions.awaiting(request)
            @lock.synchronize { @awaiting ||= true }
            [Outcome.error('error' => format(AWAITING_INPUT, name: call.name, prompt: request.prompt)),
             :awaiting, request]
          end

          # The outcome of one call, on the run's thread: its result, its
          # refusal, or {INTERRUPTED}. The first call, in call order, that
          # waits on a question gives the run its pending input.
          def settle(call, decision, result)
            return Outcome.error('error' => cut_short_text) if decision.nil?
            return refusal(decision) unless decision.allowed?

            outcome, mark, request = result
            @interrupted = true if mark == :interrupted
            @pending_input ||= request if mark == :awaiting
            mark == :halted ? halted(call, outcome) : outcome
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

          # Tools report progress from worker threads under +concurrency:+,
          # so the sinks are called one at a time.
          def progress(progress)
            @lock.synchronize do
              @on_event&.call(:tool_progress, progress.to_h.transform_keys(&:to_sym))
              @log.tool_progress(progress)
            end
          end
        end
      end
    end
  end
end
