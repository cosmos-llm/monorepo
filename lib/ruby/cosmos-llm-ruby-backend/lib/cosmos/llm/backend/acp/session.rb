# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      module Acp
        # Why a session stopped before the prompt returned. +kind+ is
        # +:rpc+ (the agent answered with an error, in +error+),
        # +:protocol+ (its answer made no sense), +:eof+, +:silent+ (the
        # watchdog fired), +:timed_out+ (a request ran past its timeout),
        # +:cancelled+ or +:io+.
        # @api private
        class Halt < StandardError
          attr_reader :kind, :error

          def initialize(kind, error = nil)
            @kind = kind
            @error = error
            super(error.to_s.empty? ? kind.to_s : "#{kind}: #{error}")
          end
        end

        # One ACP session, start to finish, on a spawned agent. Mirrors the
        # Rust +acp::client+. See {Acp} for the flow.
        #
        # Single-threaded: it reads the agent's stdout with a timeout, so the
        # watchdog, request timeouts, the cancel token and (with -1131) the
        # steering queue are checked between reads.
        class Session
          # How often the cancel token is checked while the agent is quiet.
          POLL_SECONDS = 0.05

          # Runs one turn on an ACP agent.
          #
          # @param inv [Invocation] planned with +prompt_method: :protocol+
          # @param tool_names [ToolNameMap]
          # @param emit_raw [Boolean]
          # @param cancel [#cancelled?, nil]
          # @param approver [#call, nil] answers permission requests; see {Acp}
          # @param acp [AcpSettings]
          # @param steer [SteerHandle, nil] open while the prompt runs, when
          #   the spec's steering is +rpc+; refused as +:runtime_unsupported+
          #   otherwise
          # @param sink [#call] receives each event
          # @return [RunOutcome]
          # @raise [ProtocolError] when the invocation carries no protocol turn
          def self.run(inv, sink:, tool_names: ToolNameMap.builtin, emit_raw: false, cancel: nil, approver: nil,
                       acp: AcpSettings.new, steer: nil)
            new(inv, sink: sink, tool_names: tool_names, emit_raw: emit_raw, cancel: cancel, approver: approver,
                     settings: acp, steer: steer).run
          end

          # @api private
          def initialize(inv, sink:, tool_names:, emit_raw:, cancel:, approver:, settings:, steer: nil)
            @inv = inv
            @turn = inv.protocol or raise ProtocolError,
                                          "#{inv.backend}: an ACP invocation needs a protocol turn " \
                                          '(prompt_delivery [protocol])'
            @sink = sink
            @stream = AcpStream.new(Emitter.new(backend: inv.backend, tool_names: tool_names, emit_raw: emit_raw))
            @settings = settings
            @cancel = cancel
            @approver = approver || (@turn.posture == :unattended ? UNATTENDED_APPROVER : nil)
            @framer = JsonLines.new
            @queue = []
            @next_id = 0
            @grants = []
            @records = []
            @stage = 'initialize'
            @replaying = false
            @prompting = false
            @cancel_seen = false
            @aborted = false
            @failure = nil
            @grace_until = nil
            @resumed = nil
            @steer = steer
            # The spec's rpc steering method.
            @steer_method = inv.steering.type == :rpc ? inv.steering.rpc_method : nil
            @steering = false
          end

          # @return [RunOutcome]
          def run
            @steer&.unsupported unless @steer_method
            @process = BackendProcess.spawn(@inv)
            @last_activity = now
            halt = begin
              drive
              nil
            rescue Halt => e
              e
            end
            @process.kill if halt
            exit_info = @process.wait(grace: @settings.grace)
            settle(halt, exit_info) if halt
            flush
            RunOutcome.new(exit: exit_info, session_id: @stream.session_id, completed: @stream.ended?,
                           failed: @stream.errored?, interrupted: @cancel_seen, resumed: @resumed,
                           approvals: @records.freeze)
          ensure
            @process&.kill
            @steer&.finish
          end

          private

          def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

          def settle(halt, exit_info)
            if @failure
              @stream.fail(@failure, false)
            elsif halt.kind == :cancelled && @aborted && !@cancel_seen
              @stream.prompt_finished({}, 'aborted')
            elsif halt.kind == :cancelled
              @stream.interrupt_rows
            else
              @stream.fail(*describe(halt, exit_info.stderr_tail))
            end
          end

          # The +error+ message for a halt, and whether it is worth retrying.
          def describe(halt, stderr)
            backend = @stream.backend
            tail = stderr.to_s.strip
            with_tail = ->(m) { tail.empty? ? m : "#{m}: #{tail}" }
            case halt.kind
            when :rpc then ["#{backend} #{@stage} failed: #{halt.error}", Acp.transient?(halt.error.message)]
            when :protocol then ["#{backend} #{@stage}: #{halt.error}", false]
            when :eof then [with_tail.call("#{backend} exited during #{@stage}"), false]
            when :silent then ["#{backend} printed nothing for too long during #{@stage} (idle timeout)", true]
            when :timed_out then ["#{backend} #{@stage} timed out", true]
            when :cancelled then ["#{backend} #{@stage} was cancelled", false]
            else [with_tail.call("#{backend} #{@stage}: #{halt.error}"), false]
            end
          end

          def drive
            init = call('initialize', { 'protocolVersion' => PROTOCOL_VERSION,
                                        'clientCapabilities' => {
                                          'fs' => { 'readTextFile' => false, 'writeTextFile' => false },
                                          'terminal' => false
                                        },
                                        'clientInfo' => { 'name' => 'cosmos-llm-backend', 'version' => VERSION } })
            can_load = init.is_a?(Hash) && init.dig('agentCapabilities', 'loadSession') == true
            session_id = open_session(can_load)
            @stream.session_id = session_id
            text = prompt_text

            if @turn.model
              @stage = 'model selection'
              set_model(session_id, @turn.model)
            end

            @stage = 'session/prompt'
            prompt = [{ 'type' => 'text', 'text' => text }] + @turn.images.map { |i| resource_link(i) }
            @stream.begin_prompt
            flush
            @prompting = true
            if @steer && @steer_method
              @steer.open
              @steering = true
            end
            result = begin
              call('session/prompt', { 'sessionId' => session_id, 'prompt' => prompt }, timed: false)
            ensure
              @prompting = false
              @steering = false
              @steer&.close
            end
            finish_prompt(result)
          end

          # +session/load+ when the turn resumes and the agent can, else (or
          # when the load is refused) +session/new+.
          def open_session(can_load)
            if @turn.resume_session_id && can_load
              @stage = 'session/load'
              @replaying = true
              begin
                call('session/load', { 'sessionId' => @turn.resume_session_id, 'cwd' => @inv.cwd,
                                       'mcpServers' => @turn.mcp_servers })
                @resumed = true
                return @turn.resume_session_id
              rescue Halt => e
                # The agent refused this session (it does not know it, or it
                # expired): start a new one, as for an agent that cannot
                # load at all. Anything else (timeout, EOF) still halts.
                raise unless e.kind == :rpc
              ensure
                @replaying = false
              end
            end
            @stage = 'session/new'
            r = call('session/new', { 'cwd' => @inv.cwd, 'mcpServers' => @turn.mcp_servers })
            @resumed = false if @turn.resume_session_id
            Normalize.str(r, 'sessionId') or raise Halt.new(:protocol, 'no sessionId in the response')
          end

          # The text to prompt with. A new session in place of the stored
          # one never saw the conversation: it gets the prompt that carries
          # it, when the caller gave one (-1130), after a
          # +session_reseeded+ event.
          def prompt_text
            return @turn.prompt unless @turn.fallback_prompt && @resumed == false

            flush
            @sink.call('type' => 'session_reseeded', 'backend' => @stream.backend, 'reasons' => ['resume_rejected'])
            @turn.fallback_prompt
          end

          def finish_prompt(result)
            if @failure
              @stream.fail(@failure, false)
              @failure = nil
            else
              stop = if @aborted && !@cancel_seen then 'aborted'
                     elsif @cancel_seen then 'interrupted'
                     end
              @stream.prompt_finished(result.is_a?(Hash) ? result : {}, stop)
            end
            flush
          end

          def set_model(session_id, model)
            begin
              call('session/set_config_option', { 'sessionId' => session_id, 'configId' => 'model', 'value' => model })
              return
            rescue Halt => e
              raise unless e.kind == :rpc

              first = e.error
            end
            begin
              call('session/set_model', { 'sessionId' => session_id, 'modelId' => model })
            rescue Halt => e
              raise unless e.kind == :rpc

              message = "could not select model #{model.inspect}: set_config_option: #{first.message}; " \
                        "set_model: #{e.error.message}"
              raise Halt.new(:rpc, Rpc::Error.new(code: e.error.code, message: message))
            end
          end

          # Sends a request and handles everything the agent sends until its
          # response arrives. +timed+ applies the request timeout.
          def call(method, params, timed: true)
            @next_id += 1
            id = @next_id
            write(Rpc.request(id, method, params))
            limit = timed ? @settings.request : nil
            deadline = limit && (now + limit)
            loop do
              msg = next_message(deadline)
              kind, *rest = Rpc.parse(msg)
              case kind
              when :response
                rid, result, error = rest
                if rid == id
                  raise Halt.new(:rpc, error) if error

                  return result
                end
                # A late answer to a request that already timed out.
              when :notification then notification(*rest)
              when :request then request(*rest)
              else @stream.raw(msg)
              end
              flush
            end
          end

          # The next message, watching the clock and the cancel token.
          def next_message(deadline)
            loop do
              return @queue.shift unless @queue.empty?

              silence = @settings.silence && (@last_activity + @settings.silence)
              wake = [deadline, silence, @grace_until].compact.min
              timeout = wake && [wake - now, 0].max
              timeout = [timeout || POLL_SECONDS, POLL_SECONDS].min if polling?
              chunk = @process.read(timeout: timeout)
              if chunk.nil?
                enqueue(@framer.finish)
                return @queue.shift unless @queue.empty?

                raise Halt, :eof
              elsif chunk != :timeout
                @last_activity = now
                enqueue(@framer.push(chunk))
              end
              between_reads
              next unless chunk == :timeout

              t = now
              raise Halt, :cancelled if @grace_until && t >= @grace_until
              raise Halt, :timed_out if deadline && t >= deadline
              raise Halt, :silent if silence && t >= silence
            end
          end

          # Whether the read must wake up to check something other than
          # the agent's output.
          def polling? = (@cancel && !@cancel_seen) || @steering

          # Checks the cancel token, and sends steered messages.
          def between_reads
            if @cancel && !@cancel_seen && @cancel.cancelled?
              @cancel_seen = true
              raise Halt, :cancelled unless cancel_prompt?
            end
            @steer.take.each { |text| steer_send(text) } if @steering
          end

          # Sends a steered message as the spec's steering request. Its
          # answer is not waited for: like a late response, it is ignored
          # when it comes.
          def steer_send(text)
            sid = @stream.session_id
            return unless sid

            @next_id += 1
            write(Rpc.request(@next_id, @steer_method,
                              { 'sessionId' => sid, 'prompt' => [{ 'type' => 'text', 'text' => text }] }))
            flush
            @sink.call('type' => 'input_delivered', 'text' => text)
          end

          def enqueue(frames)
            frames.each do |f|
              if f.json? then @queue << f.value
              elsif !f.value.strip.empty? then @stream.raw(f.value)
              end
            end
          end

          # Sends +session/cancel+ once, if a prompt is running, and starts
          # the grace period. Returns whether there was a prompt to cancel.
          def cancel_prompt?
            return false unless @prompting

            unless @grace_until
              sid = @stream.session_id
              write(Rpc.notification('session/cancel', { 'sessionId' => sid })) if sid
              @grace_until = now + @settings.grace
            end
            true
          end

          def notification(method, params)
            update = params.is_a?(Hash) ? params['update'] : nil
            if method == 'session/update' && update
              @stream.update(update) unless @replaying
            else
              @stream.raw({ 'method' => method, 'params' => params })
            end
          end

          def request(id, method, params)
            return permission(id, params.is_a?(Hash) ? params : {}) if method == 'session/request_permission'

            write(Rpc.error_response(id, Rpc::METHOD_NOT_FOUND, "#{method} is not offered by this client"))
          end

          def permission(id, params)
            options = Array(params['options']).filter_map { |o| PermissionOption.from_wire(o) }
            req = @stream.permission(params['toolCall'].is_a?(Hash) ? params['toolCall'] : {})
            call_id = req.call_id
            flush

            decision, asked = decide(req)
            @grants << decision.scope if decision.type == :allow_always
            outcome = Acp.choose_option(decision, options)
            failure = nil
            unless outcome
              outcome = PermissionOutcome.cancelled
              failure = "#{@stream.backend} offered no permission option matching #{decision.to_h.inspect} " \
                        "for #{req.tool} (offered: #{options.map(&:option_id).inspect})"
            end
            write(Rpc.response(id, outcome.to_wire))

            @stream.denied(call_id, denial_text(decision.reason)) if decision.type == :deny
            @aborted = true if asked && decision.type == :abort && !@cancel_seen
            @failure ||= failure
            cancel_prompt? if outcome.cancelled?
            @records << PermissionRecord.new(call_id: call_id, tool: req.tool, options: options, decision: decision,
                                             asked: asked, outcome: outcome, failure: failure)
          end

          # @return [Array(Cosmos::Llm::Decision, Boolean)] the decision, and
          #   whether the approver was asked
          def decide(req)
            return [Cosmos::Llm::Decision.abort, false] if @cancel_seen || @aborted || @failure
            if @grants.any? { |g| g.covers?(req.tool, req.input, req.hints) }
              return [Cosmos::Llm::Decision.allow, false]
            end

            @stream.approval_requested(req)
            flush
            decision = ask(req)
            # We were waiting on ourselves, not the agent.
            @last_activity = now
            unless decision
              @cancel_seen = true
              decision = Cosmos::Llm::Decision.abort
            end
            @stream.approval_resolved(req.call_id, decision)
            flush
            [decision, true]
          end

          # The approver's answer, or nil when the cancel token fired first.
          # With a token the approver runs on a thread, so a cancel is seen
          # while it decides; its late answer is then ignored.
          def ask(req)
            return Approvals.decide(@approver, req) unless @cancel

            worker = Thread.new { Approvals.decide(@approver, req) }
            until worker.join(POLL_SECONDS)
              return nil if @cancel.cancelled?
            end
            worker.value
          end

          def denial_text(reason) = reason ? "User denied: #{reason}" : 'User denied this tool call.'

          # An image as a +resource_link+ content block.
          def resource_link(image)
            path = image.start_with?('/') ? image : File.join(@inv.cwd, image)
            mime = { '.png' => 'image/png', '.jpg' => 'image/jpeg', '.jpeg' => 'image/jpeg', '.gif' => 'image/gif',
                     '.webp' => 'image/webp' }[File.extname(path).downcase]
            name = File.basename(path)
            block = { 'type' => 'resource_link', 'uri' => "file://#{path}", 'name' => name.empty? ? 'image' : name }
            block['mimeType'] = mime if mime
            block
          end

          def write(message)
            return if @process.write("#{JSON.generate(message)}\n")

            raise Halt.new(:io, "the agent's stdin is closed")
          end

          def flush = @stream.take.each { |e| @sink.call(e) }
        end
      end

      # The invocation does not fit the backend's protocol.
      class ProtocolError < StandardError; end
    end
  end
end
