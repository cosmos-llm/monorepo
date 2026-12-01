# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # How a run went: how the process exited, the backend's own session id
      # (to continue it next turn), whether the backend reported the end of
      # its turn (or, for plain text, exited cleanly), whether the run failed
      # (an +error+ event was sent), and whether it was cancelled.
      #
      # +resumed+ says whether the stored session the turn asked to resume
      # was continued: nil when the turn did not resume, or the backend gives
      # no signal (the CLI formats); an ACP agent that cannot load the
      # session gets a new one and +false+. +approvals+ lists each ACP
      # permission request and its answer ({Acp::PermissionRecord}), in
      # order. +resume_rejected+ is set when the turn tried to resume and
      # the backend's structured signal says the stored session was
      # rejected ({ResumeFailure}); it is always false for a turn that did
      # not resume.
      RunOutcome = Data.define(:exit, :session_id, :completed, :failed, :interrupted, :resumed, :approvals,
                               :resume_rejected) do
        def initialize(exit:, session_id:, completed:, failed:, interrupted:, resumed: nil, approvals: [],
                       resume_rejected: false)
          super
        end

        alias_method :completed?, :completed
        alias_method :failed?, :failed
        alias_method :interrupted?, :interrupted
      end

      # Running a turn on a backend and streaming our events. Mirrors the
      # Rust +run+ module.
      module Runner
        # How often a cancel token is checked while the backend is quiet.
        CANCEL_POLL_SECONDS = 0.05

        module_function

        # Plans, spawns and normalizes one turn, handing each event to the
        # block (or appending it to +events+) as it happens.
        #
        # A process that exits non-zero, or ends without saying its turn is
        # over, gets an +error+ event with the tail of its stderr, unless the
        # stream already carried one.
        #
        # @param spec [BackendSpec]
        # @param detected [Detected]
        # @param turn [Turn]
        # @param prompt_dir [String, nil] where prompt files go, for specs that deliver by file
        # @param claude_mcp [Symbol] how a Claude Code turn gets its MCP servers
        #   ({Planner::CLAUDE_MCP_MODES})
        # @param allow_unverified_policy [Boolean] apply the turn's tool policy
        #   without a passed canary ({Planner.plan})
        # @param tool_names [ToolNameMap, nil] the built-in map when nil
        # @param emit_raw [Boolean] send frames no other event carries as +raw+
        # @param cancel [#cancelled?, nil] a +Cosmos::Llm::CancelToken+: the
        #   process is killed and the open turn ends as +interrupted+ (an ACP
        #   agent is sent +session/cancel+ first)
        # @param approver [#call, nil] answers an ACP agent's permission
        #   requests, and a Codex app-server's +requestApproval+s
        #   ({Approvals.decide} reads its answer). Without one,
        #   +:unattended+ allows ({Acp::UNATTENDED_APPROVER}) and
        #   +:supervised+ denies.
        # @param acp [Acp::AcpSettings] the watchdog and timeouts of an ACP run
        # @param driver [DriverSettings] the watchdog, timeouts and process
        #   lifetime of a Codex app-server or pi run
        # @param input [#call, nil] answers a protocol backend's questions for
        #   a person (pi's dialogs, {PiRpc}); without one each gets its default
        # @param steer [SteerHandle, nil] takes more user messages while the
        #   turn runs (-1131): the turn keeps the backend's input channel
        #   open, when its spec has one, and the handle refuses with
        #   +:runtime_unsupported+ when it has none. Stdin is closed once the
        #   backend reports the end of its turn, never on a +tool_use+ stop.
        # @param events [#<<, nil] receives each event, when no block is given
        # @yieldparam event [Hash] an AgentEvent in its serde shape
        # @return [RunOutcome]
        # @raise [LaunchError, SpawnError, UnsupportedFormat, ProtocolError] when the turn
        #   cannot start. Once the process runs, failures are events.
        def run(spec, detected, turn, prompt_dir: nil, claude_mcp: :strict_config, allow_unverified_policy: false,
                **options, &)
          inv = Planner.plan(spec, detected, steered(turn, options), prompt_dir: prompt_dir, claude_mcp: claude_mcp,
                                                                     allow_unverified_policy: allow_unverified_policy)
          run_invocation(inv, spec.stream_format, **options, &)
        end

        # The turn, asking for an input channel when a steering handle is
        # given.
        #
        # @param turn [Turn]
        # @param options [Hash] the run's options
        # @return [Turn]
        def steered(turn, options) = options[:steer] && !turn.steer ? turn.with(steer: true) : turn

        # Like {.run}, for an {Invocation} already planned.
        #
        # @return [RunOutcome]
        def run_invocation(inv, format, tool_names: nil, emit_raw: false, cancel: nil, events: nil, approver: nil,
                           acp: Acp::AcpSettings.new, steer: nil, driver: DriverSettings.new, input: nil, &block)
          sink = block || (events ? ->(e) { events << e } : ->(_) {})
          names = tool_names || ToolNameMap.builtin
          common = { sink: sink, tool_names: names, emit_raw: emit_raw, cancel: cancel, steer: steer }
          case format.to_sym
          when :acp_json_rpc then return Acp::Session.run(inv, **common, approver: approver, acp: acp)
          when :codex_app_server then return CodexApp::Session.run(inv, **common, approver: approver, driver: driver)
          when :pi_rpc then return PiRpc::Session.run(inv, **common, input: input, driver: driver)
          end
          raise UnsupportedFormat, format.to_sym unless Normalize::FORMATS.include?(format.to_sym)

          normalizer = Normalize.for_format(format, backend: inv.backend, tool_names: tool_names || ToolNameMap.builtin,
                                                    emit_raw: emit_raw)
          process = BackendProcess.spawn(inv)
          begin
            open_steering(steer, inv, process)
            interrupted = cancelled_while_reading?(process, Reader.for(format), normalizer, cancel, sink, steer)
            settle(inv, format, process, normalizer, interrupted, sink)
          ensure
            process.kill
          end
        ensure
          steer&.finish
        end

        # @api private
        def open_steering(steer, inv, process)
          return unless steer

          inv.steering.type == :stdin_jsonl && process.stdin_open? ? steer.open : steer.unsupported
        end

        # Reads stdout to EOF, or until the cancel token fires. Steered
        # messages go to stdin between reads.
        #
        # @return [Boolean] whether it was cancelled
        def cancelled_while_reading?(process, reader, normalizer, cancel, sink, steer = nil)
          steering = steer && process.stdin_open?
          loop do
            return true if cancel&.cancelled?

            steering &&= steered_and_open?(process, normalizer, steer, sink)
            chunk = process.read(timeout: cancel || steering ? CANCEL_POLL_SECONDS : nil)
            next if chunk == :timeout
            break if chunk.nil?

            reader.push(chunk).each { |frame| normalizer.feed(frame).each(&sink) }
          end
          reader.finish.each { |frame| normalizer.feed(frame).each(&sink) }
          false
        end

        # Writes steered messages as stream-json user lines, and closes
        # stdin once the turn is over, so the CLI can exit. Never on a
        # +tool_use+ stop, which is not the end of the backend's turn.
        #
        # @return [Boolean] whether stdin is still open for steering
        def steered_and_open?(process, normalizer, steer, sink)
          steer.take.each do |text|
            if process.write_line(Planner.stream_json_user_message(text))
              sink.call('type' => 'input_delivered', 'text' => text)
            end
          end
          return true unless normalizer.ended? || !process.stdin_open?

          process.close_stdin
          steer.close
          false
        end

        # @api private
        def settle(inv, format, process, normalizer, interrupted, sink)
          if interrupted
            process.kill
            normalizer.interrupt.each(&sink)
          end
          exit_info = process.wait
          completed = normalizer.ended? || (format.to_sym == :plain && exit_info.success?)
          failed = normalizer.errored?
          if !interrupted && !failed && (!exit_info.success? || !completed)
            failed = true
            sink.call(exit_error(inv.backend, exit_info, completed))
          end
          normalizer.finish.each(&sink) if !interrupted && !failed
          RunOutcome.new(exit: exit_info, session_id: normalizer.session_id, completed: completed, failed: failed,
                         interrupted: interrupted, resume_rejected: inv.resuming && normalizer.resume_rejected?)
        end

        # @api private
        def exit_error(backend, exit_info, completed)
          how = if exit_info.code.nil? then 'was killed by a signal'
                elsif exit_info.code.zero? && !completed then 'exited before finishing its turn'
                else "exited with code #{exit_info.code}"
                end
          tail = exit_info.stderr_tail.strip
          message = tail.empty? ? "#{backend} #{how}" : "#{backend} #{how}: #{tail}"
          { 'type' => 'error', 'message' => message, 'retryable' => false }
        end
      end
    end
  end
end
