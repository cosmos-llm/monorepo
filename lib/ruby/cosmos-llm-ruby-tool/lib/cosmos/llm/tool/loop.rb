# frozen_string_literal: true

require 'json'
require 'cosmos/llm'
require 'cosmos/llm/run_timeline'

module Cosmos
  module Llm
    module Tool
      # Lifecycle marks and phases of a run. The IR lives in the client,
      # next to the +Chat+ that feeds it too; this is the same class.
      RunTimeline = Cosmos::Llm::RunTimeline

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
      #   +:finished+  the model stopped calling tools, a tool called
      #                +Session#finish!+, or a tool returned {Tool.halt}
      #   +:steps+     +max_steps+ was reached with the model still working
      #   +:budget+    the +budget+ callback stopped the run mid-flight
      #   +:loop_detected+  the loop guard, in +:halt+ mode, saw the model
      #                repeating failing calls without progress
      #   +:aborted+   the approver answered a call with +Decision.abort+
      #   +:interrupted+  the +cancel:+ token was cancelled
      #   +:timed_out+  a +deadlines:+ limit passed
      #   +:output_rejected+  the role guard, in +:abort+ mode, caught the
      #                model writing a fake +## user+ (or +assistant+,
      #                +system+) line
      #   +:awaiting_input+  a tool asked a question nothing in the run
      #                could settle; +result[:pending_input]+ holds it
      #
      # These are the Rust +StopReason+ names (+cosmos-llm-rust-tool+),
      # except +:awaiting_input+, which is the Rust +exec+ mode's
      # +awaiting_input+ stop (exit code 73): its events and verdict read
      # as +interrupted+, as the Rust core's do. A halt is +:finished+, as
      # in Rust a +Session::finish+ is: the run ended because a tool said
      # the work is done.
      #
      # ## Verbs
      #
      # {.run} is {.start} followed by {Run#complete}. {.start} returns the
      # {Run}, which can be driven one move at a time: {Run#generate} (one
      # model turn), {Run#run_tools} (the turn's calls, then the guards),
      # {Run#step} (whichever is next).
      #
      # ## Approvals and questions
      #
      # A call whose tool requires approval goes to +approver:+ first
      # ({LoopApprovals}); a denial is the call's error result, and an abort
      # answers the turn's remaining calls and ends the run. A run cannot
      # pause, so with no approver such a call is denied, and a tool that
      # returns a {Task} gets an error result saying so. A question a tool
      # asks ({Tool.ask}, the +ask_user+ tool, a subagent's) is settled from
      # the answer cache, its default or its timeout policy where it can be,
      # and otherwise stops the run with +:awaiting_input+
      # ({LoopQuestions}, +human_input:+). Use a +Cosmos::Llm::Chat+ to wait
      # for a person.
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
        #   +loop_halted+, +stream_warning+, +marker+, +deadline_reached+,
        #   +turn_finished+, +run_verdict+, and +error+ when the model call
        #   raises), for {Tool.classify_run} or a session log. A call that
        #   runs adds +tool_started+; a streamed turn logs a +text_delta+
        #   (and +thinking_delta+) per chunk, as Rust does, instead of one
        #   for the whole reply; +retry_decided+ comes with +run_retry:+.
        #   Each call of a reply is a +tool_call_started+ as the reply
        #   arrives. A call that needs approval adds +approval_requested+ and
        #   +approval_resolved+ when the approver is asked, a question
        #   +input_requested+ and +input_resolved+ / +input_failed+
        #   ({LoopQuestions}), and the run ends with one +timeline+ event
        #   (after +error+ on a failed run).
        # @param approver [#call, nil] asked with an {ApprovalRequest} about
        #   each call whose tool requires approval; returns a {Decision}, or
        #   true / false (see {LoopApprovals})
        # @param tool_options [Hash] as for +Cosmos::Llm::Chat#with_tool_options+:
        #   +choice:+ (a portable +Cosmos::Llm::ToolChoice+; a forced
        #   choice holds for the first turn only), +calls:+ (+:one+ or an
        #   Integer cap per turn; calls past it get an error result and a
        #   +tool_calls_capped+ event), +concurrency:+ (+:threads+ runs a
        #   turn's calls on a pool, results in call order; an +exclusive+
        #   tool runs alone) and +workers:+. Approvals are still asked one
        #   call at a time, before any call of the turn runs. +rounds:+ and
        #   +around:+ are not taken (+max_steps+ is the cap here).
        # @param context_budget [Cosmos::Llm::ContextBudget, Hash, nil] as for
        #   +Cosmos::Llm::Chat#with_context_budget+: each turn's request
        #   carries tool results cut to +per_result:+ and, over
        #   +per_request:+, the oldest results left out (a few at a time);
        #   +result[:messages]+ keeps them whole.
        # @param cancel [Cosmos::Llm::CancelToken, nil] cancelling it (from
        #   any thread) ends the run with +:interrupted+ and a valid
        #   history: the text a cancelled stream showed is kept, calls that
        #   did not run answer {INTERRUPTED}, and a tool can stop early with
        #   +Cosmos::Llm::CancelToken.check!+ (Rust +090-loop-interrupts+)
        # @param role_guard [Symbol, nil] what a fake +## user+ /
        #   +## assistant+ / +## system+ line in a reply does ({ROLE_GUARDS}):
        #   +:abort+ (the default) drops it and the rest of the reply, runs
        #   none of the reply's tool calls and ends the run with
        #   +:output_rejected+; +:warn+ drops the text and carries on;
        #   +:off+. The dropped text reaches neither the history nor
        #   +on_event+; a +stream_warning+ event and an +on_event+
        #   +:stream_warning+ (a +Cosmos::Llm::Integrity::StreamWarning+)
        #   report it. A streamed reply is read to its end either way.
        # @param done_marker [Cosmos::Llm::Integrity::MarkerProtocol, true, nil]
        #   ask the model to write a nonce-keyed done marker when it has
        #   finished (+true+ is +MarkerProtocol.done+): its prompt section
        #   is added to the system prompt, and every reply's markers are
        #   stripped from its text and reported as +marker+ events (and
        #   +on_event+ +:marker+). The verdict's completion is then
        #   +done_authenticated+ only for an authenticated marker outside a
        #   code fence and followed by text, and +no_signal+ without one.
        # @param output_contract [OutputContract, Hash, String, nil] a file
        #   the run must produce; checked against +output_fs:+ and the
        #   paths the run's successful writing calls named (a call whose
        #   {CallTraits} write, with a +file_path+ or +path+ argument)
        # @param output_fs [Object] where the contract's file is read: a
        #   preset +Workspace+, a +VirtualFilesystem::Store+, a directory
        #   path or a Hash of path => content ({ContractFs.coerce});
        #   required with +output_contract:+
        # @param deadlines [Deadlines, Hash, nil] time limits on the run:
        #   +total_ms+, +per_step_ms+ (re-armed at each model turn) and
        #   +idle_ms+ (silence from a streaming model, reset by every
        #   chunk). A limit that passes stops the run as a cancel does, and
        #   it returns with +:timed_out+, the text streamed so far kept,
        #   calls left without a result answered {TIMED_OUT}, a
        #   +deadline_reached+ event (+on_event+ +:deadline_reached+, a
        #   {DeadlineHit}) and +result[:deadline]+. The limits are checked
        #   at every stream event, before each turn and each tool call, and
        #   wherever a tool checks +Cosmos::Llm::CancelToken+; a watchdog
        #   thread wakes token waits on time. A run that timed out is not
        #   retried.
        # @param clock [#call, nil] monotonic seconds for the deadlines (a
        #   test's fake clock; with one, no watchdog thread runs)
        # @param human_input [Hash, nil] how the run settles its tools'
        #   questions ({LoopQuestions}): +cache:+ (an answer cache, such as
        #   a {MemoryAnswerCache}), the scope ids +run:+, +conversation:+
        #   (both default to the chat's id) and +project:+, and
        #   +timeout_ms:+ / +on_timeout:+ for questions without a timeout.
        #   Without it, a question is still settled by its default or
        #   timeout, or stops the run.
        # @param run_retry [RunRetry, RunRetryPolicy, Hash, true, nil]
        #   recover from a failed model call when no side effect would
        #   repeat ({RunRetry}): retry the run from where the attempt began,
        #   or resume it after tools ran. +true+ is the default policy (one
        #   recovery). Each decision is a +retry_decided+ event and an
        #   +on_event+ +:retry_decided+ with +{ attempt:, decision: }+; the
        #   result's +steps_taken+ and +usage+ count every attempt. Off by
        #   default.
        # @param timeline [RunTimeline::Recorder, nil] records the run's
        #   lifecycle marks and phases from its events (a new one by
        #   default; pass one to inject a clock). Sealed as the run ends:
        #   +result[:timeline]+, the +timeline+ event and the +timeline+
        #   instrumentation event. One timeline spans every +run_retry:+
        #   attempt.
        # @yield [call] optional block to handle a tool call instead of dispatching
        #   through +tools+. Receives a ToolCall and must return the result content.
        #   Takes priority over registry dispatch when given.
        # @yieldparam call [ToolCall] a normalized tool call to execute
        # @yieldreturn [String, Hash, Cosmos::Llm::Block, Array, Outcome] the
        #   result, read by {Outcome.from}: text, a Hash sent as JSON (an
        #   error when it has +error+), content blocks, or an Outcome
        # @return [Hash] +{ text:, steps_taken:, reason:, usage:, messages:,
        #   loop_detections:, chat:, halted:, ledger: }+ — the model's final text, turns taken,
        #   why the run ended (+:finished+, +:steps+, +:budget+,
        #   +:loop_detected+, +:aborted+, +:interrupted+,
        #   +:output_rejected+, +:timed_out+ or +:awaiting_input+), the summed +Cosmos::Llm::Usage+ of every turn,
        #   the history as +Cosmos::Llm::Message+ values (led by the system
        #   message when there is one), every {LoopDetection} in order,
        #   the +Cosmos::Llm::Chat+ the run used, which can be continued, and
        #   the text of the first {Tool.halt} result (nil when no tool halted),
        #   and +ledger:+, a {UsageLedger} of each request (subagents'
        #   usage marked inherited and left out of its +total+), closed
        #   against the chat's own usage; +finish_reason:+, the last
        #   reply's, and +verdict:+, a {RunVerdict}: the {Completion} and
        #   the contract's {DeliverableCheck}, also sent as a +run_verdict+
        #   event when the run ends; +deadline:+, the {DeadlineHit} that
        #   stopped a +:timed_out+ run; +timeline:+, the run's
        #   {RunTimeline} (sealed once the run is done); and
        #   +pending_input:+, the {HumanInputRequest} that stopped an
        #   +:awaiting_input+ run (nil otherwise).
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
        # @example Run a turn's calls on threads, at most three per turn
        #   Loop.run(client: client, tools: registry, user: msg,
        #            tool_options: { concurrency: :threads, calls: 3 })
        # @example Keep big results out of the window
        #   Loop.run(client: client, tools: registry, user: msg,
        #            context_budget: { per_result: 0.1, per_request: 0.6 })
        def self.run(client:, tools:, user:, system: nil, max_steps: 10, schema: nil, format: nil, run_retry: nil,
                     **options, &dispatch)
          deprecated_options(schema: schema, format: format)
          retrier = RunRetry.coerce(run_retry)
          log = []
          options = options.merge(events: EventTee.new(log, options[:events])) if retrier
          run = start(client: client, tools: tools, user: user, system: system, max_steps: max_steps, **options,
                      &dispatch)
          run.finishing { retrier ? retrier.run(run, log: log) : run.complete }
        end

        # The options {.start} takes besides the client, tools, user
        # message, system prompt and step cap (see {.run}).
        START_OPTIONS = %i[session budget on_event loop_guard events stream approver cancel tool_options
                           context_budget timeline role_guard done_marker output_contract output_fs
                           deadlines clock human_input].freeze

        # Sends each event to the retry's log and to the caller's sink.
        # @api private
        class EventTee
          def initialize(log, sink)
            @log = log
            @sink = sink
          end

          def <<(event)
            @log << event
            @sink << event if @sink
            self
          end
        end
        private_constant :EventTee

        # Starts a run without running it, for a caller that drives it one
        # verb at a time: {Run#generate}, {Run#run_tools}, {Run#step},
        # {Run#complete}. Takes the options of {.run} (except the
        # deprecated +schema:+ and +format:+).
        #
        # @return [Run]
        # @raise [ArgumentError] if +client+ has no +reply+
        # @example
        #   run = Loop.start(client: client, tools: registry, user: msg)
        #   run.step until run.done?
        #   run.result[:reason]
        def self.start(client:, tools:, user:, system: nil, max_steps: 10, **options, &dispatch)
          unknown = options.keys - START_OPTIONS
          unless unknown.empty?
            raise ArgumentError, "unknown keyword#{'s' if unknown.size > 1}: #{unknown.map(&:inspect).join(', ')}"
          end

          Run.new(client: client, tools: tools, user: user, system: system, max_steps: max_steps, options: options,
                  &dispatch)
        end

        # Writes a run's AgentEvents, in the Rust serde shape, to a sink,
        # and feeds each to the run's timeline recorder, as Rust's +emit+
        # does.
        # @api private
        class EventLog
          def initialize(sink, timeline: nil)
            @sink = sink
            @timeline = timeline
          end

          def turn_started(turn)
            emit('type' => 'turn_started', 'turn' => turn)
          end

          # Runs the model call; an error is logged, then raised again. A
          # cancel is not an error: the turn finishes as interrupted.
          def model_call
            yield
          rescue Cosmos::Llm::CancelledError
            raise
          rescue StandardError => e
            emit('type' => 'error', 'message' => e.message, 'retryable' => Cosmos::Llm::Failure.retryable?(e))
            raise
          end

          def text(text)
            emit('type' => 'text_delta', 'text' => text) unless text.empty?
          end

          def thinking(text)
            emit('type' => 'thinking_delta', 'text' => text) unless text.to_s.empty?
          end

          # One streamed chunk's text and thinking, as Rust's deltas.
          def chunk(chunk)
            text(chunk.delta)
            thinking(chunk.thinking.text) if chunk.thinking.respond_to?(:text)
          end

          def tool_started(call)
            emit('type' => 'tool_started', 'call_id' => call.id.to_s)
          end

          def retry_decided(attempt, decision)
            emit('type' => 'retry_decided', 'attempt' => attempt, 'decision' => decision.to_h)
          end

          # The reply's calls as it arrived (Rust's +tool_call_started+);
          # +tool_call_ready+ follows when the run takes them up.
          def calls_started(calls)
            calls.each do |call|
              emit('type' => 'tool_call_started', 'call_id' => call.id.to_s, 'name' => call.name.to_s)
            end
          end

          def calls_ready(calls)
            calls.each do |call|
              emit('type' => 'tool_call_ready', 'call_id' => call.id.to_s, 'name' => call.name.to_s,
                   'input' => call.input)
            end
          end

          def tool_finished(call, outcome)
            emit('type' => 'tool_finished', 'call_id' => call.id.to_s, 'result' => outcome.to_h)
          end

          # The calls of a turn that did not log their own +tool_finished+
          # as they ended (denied, capped, interrupted before they ran).
          def tool_results(calls, outcomes, logged)
            calls.zip(outcomes) { |call, outcome| tool_finished(call, outcome) unless logged.include?(call.id) }
          end

          def approval_requested(request)
            emit('type' => 'approval_requested', 'request' => request.to_h)
          end

          def approval_resolved(call_id, decision)
            emit('type' => 'approval_resolved', 'call_id' => call_id.to_s, 'decision' => decision.to_h)
          end

          # An +input_requested+, +input_resolved+ or +input_failed+ event
          # ({LoopQuestions}), already in the Rust shape.
          def input(event)
            emit(event)
          end

          # The sealed timeline, which the recorder ignores.
          def timeline(timeline)
            emit('type' => 'timeline', 'timeline' => timeline.to_h)
          end

          # A tool's progress, as the Rust +tool_output_delta+ event.
          def tool_progress(progress)
            emit('type' => 'tool_output_delta', 'call_id' => progress.call_id.to_s, 'chunk' => progress.message)
          end

          def loop_event(type, detection)
            emit('type' => type, 'detection' => detection.to_h)
          end

          # A stream filter removed something from a reply.
          def stream_warning(warning)
            emit('type' => 'stream_warning', 'warning' => warning.to_h)
          end

          # A marker a stream filter stripped from a reply.
          def marker(marker)
            emit('type' => 'marker', 'marker' => marker.to_h)
          end

          # A deadline passed.
          def deadline_reached(hit)
            emit('type' => 'deadline_reached', 'hit' => hit.to_h)
          end

          # The run's verdict, once it ends.
          def run_verdict(verdict)
            emit('type' => 'run_verdict', 'verdict' => verdict.to_h)
          end

          def turn_finished(turn, stop)
            emit('type' => 'turn_finished', 'turn' => turn, 'stop' => { 'type' => stop.to_s })
          end

          private

          def emit(event)
            @timeline&.observe(event)
            @sink << event if @sink
          end
        end
        private_constant :EventLog

        # @api private
        def self.deprecated_options(**given)
          given.each do |name, value|
            next if value.nil?

            warn("Cosmos::Llm::Tool::Loop.run: #{name}: is ignored; the client's protocol lowers the " \
                 'neutral history and tool schemas', uplevel: 2, category: :deprecated)
          end
        end
        private_class_method :deprecated_options

        # Why a run cannot wait for a task.
        CANNOT_WAIT = 'this run cannot wait for it (use a Cosmos::Llm::Chat)'

        # What a call answers when the run stopped for its question
        # (+format+ with +name:+ and +prompt:+).
        AWAITING_INPUT = '%<name>s asked "%<prompt>s"; the run stopped to wait for the answer'

        # What a call answers when an earlier call of its turn stopped the
        # run for input before it ran.
        NOT_RUN_AWAITING = 'Not run: the run stopped to wait for input.'

        # What a call answers when the run was interrupted before it ran,
        # or while it ran (the Rust text).
        INTERRUPTED = 'Interrupted by user'
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
