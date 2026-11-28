# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # A driver for +codex app-server+: Codex's JSON-RPC protocol over
      # stdio. The Ruby half of the Rust crate's +codex_app+ module
      # (lib/TODO/-1129).
      #
      # A spec only says how to start it:
      #
      #   {"id": "codex-app-server", "bins": ["codex"],
      #    "args": [{"args": ["app-server"]}],
      #    "prompt_delivery": {"methods": ["protocol"]},
      #    "stream_format": "codex_app_server", "approvals": "routed"}
      #
      # {Runner.run} then does, for that spec ({Session}):
      #
      # 1. +initialize+ and +initialized+. The server's version is read from
      #    its +userAgent+; from {PATCH_PREVIEW_VERSION} on, threads ask for
      #    patch previews (+features.apply_patch_streaming_events+).
      # 2. +thread/resume+ when the turn resumes a thread, otherwise (or when
      #    the resume is refused) +thread/start+. A thread the server says is
      #    archived is unarchived (+thread/unarchive+, within
      #    {DriverSettings#unarchive_timeout_ms}) and resumed once more; if
      #    that fails too the driver gives it up and starts a new thread,
      #    seeded with {ProtocolTurn#fallback_prompt} after a
      #    +session_reseeded+ event.
      # 3. +turn/start+ with a text input and a +localImage+ per image. Its
      #    notifications become events ({CodexAppStream}); +turn/completed+
      #    ends the run.
      # 4. On cancellation, +turn/interrupt+; the process is shut down if the
      #    turn has not ended within {DriverSettings#cancel_grace_ms}.
      # 5. Shutdown by the rules in {Driver}.
      #
      # == Posture and approvals
      #
      #   posture      approvalPolicy  sandbox
      #   supervised   untrusted       workspace-write
      #   unattended   never           danger-full-access
      #
      # A supervised thread sends +item/commandExecution/requestApproval+ and
      # +item/fileChange/requestApproval+. Each goes to the run's approver as
      # a +Cosmos::Llm::ApprovalRequest+ whose +origin+ is the backend,
      # between +approval_requested+ and +approval_resolved+, and the
      # decision goes back as Codex's own ({.decision_wire}). Without an
      # approver a supervised call is declined. Every other server request
      # is refused with JSON-RPC +-32601+, so nothing waits on an answer that
      # never comes.
      module CodexApp
        # The first server version that streams patch previews.
        PATCH_PREVIEW_VERSION = [0, 123, 0].freeze

        # The server requests routed to the approver.
        APPROVAL_METHODS = %w[item/commandExecution/requestApproval item/fileChange/requestApproval].freeze

        module_function

        # The server version in an +initialize+ result's +userAgent+.
        #
        # @param user_agent [String]
        # @return [Array(Integer, Integer, Integer), nil]
        # @example
        #   Cosmos::Llm::Backend::CodexApp.server_version('codex_cli_rs/0.153.4 (Linux 6.6) vscode/1.0')
        #   # => [0, 153, 4]
        def server_version(user_agent)
          first = user_agent.to_s.split.first or return nil
          _, version = first.split('/', 2)
          return nil unless version

          parts = version.split(/[+-]/).first.to_s.split('.')
          nums = parts.first(3).map { |p| Integer(p, 10, exception: false) }
          nums.size == 3 && nums.none?(&:nil?) ? nums : nil
        end

        # Codex's answer for one of our decisions.
        #
        # @param decision [Cosmos::Llm::Decision]
        # @return [String]
        # @example
        #   Cosmos::Llm::Backend::CodexApp.decision_wire(Cosmos::Llm::Decision.deny('no')) # => "decline"
        def decision_wire(decision)
          case decision.type
          when :allow then 'accept'
          when :allow_always then 'acceptForSession'
          when :abort then 'cancel'
          else 'decline'
          end
        end

        # One turn on +codex app-server+, start to finish.
        class Session
          Halt = Driver::Halt
          DECLINE = Cosmos::Llm::Decision.deny('no approver is configured for this supervised Codex run')

          # Runs one turn.
          #
          # @param inv [Invocation] planned with +prompt_method: :protocol+
          # @param sink [#call] receives each event
          # @param tool_names [ToolNameMap]
          # @param emit_raw [Boolean]
          # @param cancel [#cancelled?, nil]
          # @param approver [#call, nil]
          # @param driver [DriverSettings]
          # @param steer [SteerHandle, nil] refused: the app-server takes no
          #   input during a turn
          # @return [RunOutcome]
          # @raise [ProtocolError] when the invocation carries no protocol turn
          def self.run(inv, sink:, tool_names: ToolNameMap.builtin, emit_raw: false, cancel: nil, approver: nil,
                       driver: DriverSettings.new, steer: nil)
            new(inv, sink: sink, tool_names: tool_names, emit_raw: emit_raw, cancel: cancel, approver: approver,
                     driver: driver, steer: steer).run
          end

          # @api private
          def initialize(inv, sink:, tool_names:, emit_raw:, cancel:, approver:, driver:, steer:)
            @inv = inv
            @turn = inv.protocol or raise ProtocolError,
                                          "#{inv.backend}: a codex app-server invocation needs a protocol turn " \
                                          '(prompt_delivery [protocol])'
            @sink = sink
            @stream = CodexAppStream.new(Emitter.new(backend: inv.backend, tool_names: tool_names, emit_raw: emit_raw))
            @settings = driver
            @cancel = cancel
            @approver = approver || (@turn.posture == :unattended ? ->(_) { Cosmos::Llm::Decision.allow } : nil)
            @steer = steer
            @next_id = 0
            @stage = 'initialize'
            @thread_id = nil
            @resumed = nil
            @aborted = false
            @grace_until = nil
            @unarchives = 0
          end

          # @return [RunOutcome]
          def run
            @steer&.unsupported
            @process = BackendProcess.spawn(@inv)
            @line = Driver::Line.new(@process, @settings, @cancel)
            halt = begin
              drive
              nil
            rescue Halt => e
              e
            end
            exit_info = Driver.finish_process(@process, @settings, halt)
            settle(halt, exit_info) if halt
            flush
            RunOutcome.new(exit: exit_info, session_id: @stream.session_id, completed: @stream.ended?,
                           failed: @stream.errored?, interrupted: @line.cancelled?, resumed: @resumed)
          ensure
            @process&.kill
            @steer&.finish
          end

          private

          def settle(halt, exit_info)
            if halt.kind == :cancelled
              @stream.interrupt_rows
            else
              @stream.fail(*Driver.describe(@stream.backend, @stage, halt, exit_info.stderr_tail))
            end
          end

          def drive
            init = call('initialize', { 'clientInfo' => { 'name' => 'cosmos-llm-backend', 'title' => 'cosmos-llm',
                                                          'version' => VERSION },
                                        'capabilities' => nil }, request_deadline)
            notify('initialized', {})
            version = CodexApp.server_version(Normalize.str(init, 'userAgent'))
            params = thread_params(version)
            open_thread(params)
            @stream.session_id = @thread_id
            start_turn(prompt_text)
            @stage = 'the turn'
            handle(@line.next(@grace_until), nil) until @stream.ended?
            flush
          end

          def thread_params(version)
            policy, sandbox = if @turn.posture == :unattended
                                %w[never
                                   danger-full-access]
                              else
                                %w[untrusted workspace-write]
                              end
            params = { 'cwd' => @inv.cwd, 'approvalPolicy' => policy, 'sandbox' => sandbox }
            params['model'] = @turn.model if @turn.model
            if version && (version <=> PATCH_PREVIEW_VERSION) >= 0
              params['config'] = { 'features.apply_patch_streaming_events' => true }
            end
            params
          end

          def open_thread(params)
            if (id = @turn.resume_session_id)
              @stage = 'thread/resume'
              @thread_id = resume(id, params)
              @resumed = !@thread_id.nil?
            end
            return if @thread_id

            @stage = 'thread/start'
            r = call('thread/start', params, request_deadline)
            @thread_id = Normalize.str(r.is_a?(Hash) ? r['thread'] : nil, 'id') or
              raise Halt.new(:protocol, 'no thread id in the response')
          end

          # Resumes +id+, unarchiving it once if the server says it is
          # archived. nil when the thread cannot be resumed.
          def resume(id, params)
            p = params.merge('threadId' => id)
            loop do
              r = call('thread/resume', p, request_deadline)
              return Normalize.str(r.is_a?(Hash) ? r['thread'] : nil, 'id') || id
            rescue Halt => e
              raise unless e.kind == :rpc
              return nil unless archived?(e.error) && @unarchives.zero?

              @unarchives += 1
              @stage = 'thread/unarchive'
              begin
                call('thread/unarchive', { 'threadId' => id }, Driver.now + @settings.unarchive)
              rescue Halt => u
                # Refused or too slow: give the thread up.
                return nil if %i[rpc timed_out].include?(u.kind)

                raise
              end
              @stage = 'thread/resume'
            end
          end

          def archived?(error) = error.message.downcase.include?('is archived')

          def prompt_text
            return @turn.prompt unless @turn.fallback_prompt && @resumed == false

            flush
            @sink.call('type' => 'session_reseeded', 'backend' => @stream.backend, 'reasons' => ['resume_rejected'])
            @turn.fallback_prompt
          end

          def start_turn(text)
            input = [{ 'type' => 'text', 'text' => text, 'text_elements' => [] }]
            input += @turn.images.map do |i|
              { 'type' => 'localImage', 'path' => i.start_with?('/') ? i : File.join(@inv.cwd, i) }
            end
            start = { 'threadId' => @thread_id, 'input' => input, 'summary' => 'auto' }
            start['model'] = @turn.model if @turn.model
            @stage = 'turn/start'
            r = call('turn/start', start, nil)
            id = Normalize.str(r.is_a?(Hash) ? r['turn'] : nil, 'id')
            @stream.turn_id ||= id if id
          end

          def request_deadline = @settings.request && (Driver.now + @settings.request)

          def notify(method, params) = @line.write(JsonRpc.notification(method, params))

          # Sends a request and handles everything until its response.
          def call(method, params, deadline)
            @next_id += 1
            id = @next_id
            @line.write(JsonRpc.request(id, method, params))
            loop do
              wake = [deadline, @grace_until].compact.min
              got = handle(@line.next(wake), id)
              if got
                _, result, error = got
                raise Halt.new(:rpc, error) if error

                return result
              end
              raise Halt, :timed_out if deadline && Driver.now >= deadline
            end
          end

          # Handles one thing from the line; returns the response to
          # +waiting+ when it is that.
          def handle(got, waiting)
            kind, value = got
            case kind
            when :msg then return message(value, waiting)
            when :text then @stream.raw(value)
            when :eof then raise Halt, :eof
            when :silent then raise Halt, :silent
            when :cancel then interrupt
            when :deadline then raise Halt, :cancelled if @grace_until && Driver.now >= @grace_until
            end
            flush
            nil
          end

          def message(value, waiting)
            kind, *rest = JsonRpc.parse(value)
            case kind
            when :response
              # A late answer, or the answer to +turn/interrupt+, is dropped.
              return [rest[0], rest[1], rest[2]] if waiting && rest[0] == waiting
            when :notification then @stream.notification(*rest)
            when :request then request(*rest)
            else @stream.raw(value)
            end
            flush
            nil
          end

          # Asks the server to stop the turn, once, and starts the grace period.
          def interrupt
            return if @grace_until
            # No turn yet: nothing to interrupt.
            raise Halt, :cancelled unless @thread_id && @stream.turn_id

            @next_id += 1
            @line.write(JsonRpc.request(@next_id, 'turn/interrupt',
                                        { 'threadId' => @thread_id, 'turnId' => @stream.turn_id }))
            @grace_until = Driver.now + @settings.cancel_grace
          end

          def request(id, method, params)
            unless APPROVAL_METHODS.include?(method)
              return @line.write(JsonRpc.error_response(id, JsonRpc::METHOD_NOT_FOUND,
                                                        "unsupported request: #{method}"))
            end

            req = @stream.approval(method, params)
            decision = if @line.cancelled? || @aborted
                         Cosmos::Llm::Decision.abort
                       else
                         @stream.approval_requested(req)
                         flush
                         answer = ask(req)
                         @line.touch
                         answer || Cosmos::Llm::Decision.abort
                       end
            @stream.approval_resolved(req.call_id, decision)
            flush
            @aborted = true if decision.type == :abort
            @line.write(JsonRpc.response(id, { 'decision' => CodexApp.decision_wire(decision) }))
          end

          # The approver's answer, or nil when the cancel token fired first.
          def ask(req)
            return DECLINE unless @approver
            return Approvals.decide(@approver, req) unless @cancel

            worker = Thread.new { Approvals.decide(@approver, req) }
            until worker.join(Driver::POLL_SECONDS)
              return nil if @cancel.cancelled?
            end
            worker.value
          end

          def flush = @stream.take.each { |e| @sink.call(e) }
        end
      end
    end
  end
end
