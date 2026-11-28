# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # How a run went: how the process exited, the backend's own session id
      # (to continue it next turn), whether the backend reported the end of
      # its turn (or, for plain text, exited cleanly), whether the run failed
      # (an +error+ event was sent), and whether it was cancelled.
      RunOutcome = Data.define(:exit, :session_id, :completed, :failed, :interrupted) do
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
        # @param tool_names [ToolNameMap, nil] the built-in map when nil
        # @param emit_raw [Boolean] send frames no other event carries as +raw+
        # @param cancel [#cancelled?, nil] a +Cosmos::Llm::CancelToken+: the
        #   process is killed and the open turn ends as +interrupted+
        # @param events [#<<, nil] receives each event, when no block is given
        # @yieldparam event [Hash] an AgentEvent in its serde shape
        # @return [RunOutcome]
        # @raise [LaunchError, SpawnError, UnsupportedFormat] when the turn
        #   cannot start. Once the process runs, failures are events.
        def run(spec, detected, turn, prompt_dir: nil, **, &)
          inv = Planner.plan(spec, detected, turn, prompt_dir: prompt_dir)
          run_invocation(inv, spec.stream_format, **, &)
        end

        # Like {.run}, for an {Invocation} already planned.
        #
        # @return [RunOutcome]
        def run_invocation(inv, format, tool_names: nil, emit_raw: false, cancel: nil, events: nil, &block)
          sink = block || (events ? ->(e) { events << e } : ->(_) {})
          normalizer = Normalize.for_format(format, backend: inv.backend, tool_names: tool_names || ToolNameMap.builtin,
                                                    emit_raw: emit_raw)
          process = BackendProcess.spawn(inv)
          begin
            interrupted = cancelled_while_reading?(process, Reader.for(format), normalizer, cancel, sink)
            settle(inv, format, process, normalizer, interrupted, sink)
          ensure
            process.kill
          end
        end

        # Reads stdout to EOF, or until the cancel token fires.
        #
        # @return [Boolean] whether it was cancelled
        def cancelled_while_reading?(process, reader, normalizer, cancel, sink)
          loop do
            return true if cancel&.cancelled?

            chunk = process.read(timeout: cancel ? CANCEL_POLL_SECONDS : nil)
            next if chunk == :timeout
            break if chunk.nil?

            reader.push(chunk).each { |frame| normalizer.feed(frame).each(&sink) }
          end
          reader.finish.each { |frame| normalizer.feed(frame).each(&sink) }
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
                         interrupted: interrupted)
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
