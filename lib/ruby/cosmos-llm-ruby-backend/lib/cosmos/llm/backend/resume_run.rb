# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # {Resume.run}: the run driver for a resumable turn. The guard, the
      # IRs and the prompt builders are in +resume.rb+.
      module Resume
        # What passed through a run's event stream: every event (for
        # {ResumeFailure.detect}), and the input tokens of its last model
        # call.
        # @api private
        Tap = Struct.new(:seen, :last_input_tokens)

        module_function

        # Runs a turn that continues +record+'s session when {ResumeGuard}
        # allows it, and reseeds a new one with the conversation when it
        # does not or when the backend rejects the resume. See {Resume}.
        #
        # +turn.prompt+ is the new message; +turn.resume_session_id+ is
        # ignored, since the guard decides. Events go to the block (or
        # +events+) as in {Runner.run}, except that a CLI's resumed attempt
        # is held back until it shows output, so a rejected attempt never
        # reaches the caller. Every +session_reseeded+ event comes before
        # the turn's first +turn_started+.
        #
        # @param spec [BackendSpec]
        # @param detected [Detected]
        # @param turn [Turn]
        # @param conversation [Conversation]
        # @param record [ResumeRecord, nil]
        # @param prompt_dir [String, nil]
        # @param events [#<<, nil] receives each event, when no block is given
        # @param options the other {Runner.run_invocation} options
        # @yieldparam event [Hash]
        # @return [ResumeRun]
        # @raise as {Runner.run}
        def run(spec, detected, turn, conversation, record, prompt_dir: nil, events: nil, claude_mcp: :strict_config,
                **options, &block)
          sink = block || (events ? ->(e) { events << e } : ->(_) {})
          state = conversation.state(spec.id, turn)
          verdict = spec.resume.none? ? ResumeVerdict.fresh(:unsupported) : ResumeGuard.evaluate(record, state)
          report = { verdict: verdict, handle: record&.handle_digest, attempted: false, rejection: nil,
                     auto_reseeded: false, runs: 1 }
          fresh = reseed_prompt(conversation, turn.prompt, stable: true, transcript: true)
          plan = lambda do |t|
            Planner.plan(spec, detected, Runner.steered(t, options), prompt_dir: prompt_dir, claude_mcp: claude_mcp)
          end

          outcome, tap =
            if verdict.resume? && record
              resumed(spec, turn, record, conversation, fresh, report, plan, sink, options,
                      include_stable: ResumeGuard.include_stable?(record, state, verdict))
            else
              abandoned = verdict.reasons.select { |r| ABANDONING.include?(r) }
              unless abandoned.empty?
                report[:auto_reseeded] = true
                sink.call(reseeded(spec, abandoned))
              end
              sent(report, fresh)
              tapped(plan.call(turn.with(prompt: fresh.text, resume_session_id: nil)), spec, sink, false, options)
            end

          ResumeRun.new(outcome: outcome, report: ResumeReport.new(**report),
                        record: next_record(spec, turn, state, conversation, outcome, tap))
        end

        # The attempt to continue the stored session, and the fresh re-run
        # when a CLI rejects it.
        # @api private
        def resumed(spec, turn, record, conversation, fresh, report, plan, sink, options, include_stable:)
          report[:attempted] = true
          prompt = reseed_prompt(conversation, turn.prompt, stable: include_stable, transcript: false)
          inv = plan.call(turn.with(prompt: prompt.text, resume_session_id: record.session_id))
          acp = spec.protocol?
          inv = inv.with(protocol: inv.protocol.with(fallback_prompt: fresh.text)) if inv.protocol
          held = []
          outcome, tap = tapped(inv, spec, sink, !acp, options, held: held)
          rejection = ResumeFailure.detect(spec, true, outcome, tap.seen)
          report[:rejection] = rejection
          if rejection.nil?
            held.each { |e| sink.call(e) }
            sent(report, prompt)
            return [outcome, tap]
          end

          report[:auto_reseeded] = true
          sent(report, fresh)
          # The protocol driver (ACP, Codex app-server, pi) already sent
          # the fallback prompt to a new session, and said so on the stream.
          return [outcome, tap] if acp

          sink.call(reseeded(spec, [:resume_rejected]))
          report[:runs] = 2
          tapped(plan.call(turn.with(prompt: fresh.text, resume_session_id: nil)), spec, sink, false, options)
        end

        # Runs an invocation, passing its events on. With +hold+, events are
        # kept in +held+ until one shows progress, so a rejected resume can
        # be dropped.
        # @api private
        def tapped(inv, spec, sink, hold, options, held: [])
          tap = Tap.new([], nil)
          holding = hold
          outcome = Runner.run_invocation(inv, spec.stream_format, **options) do |e|
            tap.last_input_tokens = e.dig('turn', 'prompt_tokens') if e['type'] == 'usage'
            tap.seen << e
            if holding && ResumeFailure.progress?(e)
              holding = false
              held.each { |h| sink.call(h) }
              held.clear
            end
            holding ? held << e : sink.call(e)
          end
          [outcome, tap]
        end

        # @api private
        def reseeded(spec, reasons)
          { 'type' => 'session_reseeded', 'backend' => spec.id, 'reasons' => reasons.map(&:to_s) }
        end

        # @api private
        def sent(report, prompt)
          report[:transcript_sent] = prompt.transcript_sent
          report[:stable_sent] = prompt.stable_sent
          report[:continuation_expanded] = prompt.continuation_expanded
        end

        # @api private
        def next_record(spec, turn, state, conversation, outcome, tap)
          sid = outcome.session_id || turn.new_session_id
          return nil unless sid

          ResumeRecord.new(backend: spec.id, session_id: sid, model: state.model, cwd: turn.cwd,
                           stable_prompt_hash: conversation.stable_prompt_hash,
                           last_input_tokens: tap.last_input_tokens)
        end
      end
    end
  end
end
