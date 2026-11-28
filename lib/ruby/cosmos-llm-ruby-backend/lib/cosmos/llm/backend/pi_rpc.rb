# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # A driver for +pi --mode rpc+: pi's JSON-lines commands and events.
      # The Ruby half of the Rust crate's +pi_rpc+ module (lib/TODO/-1129).
      #
      # pi's RPC mode is not JSON-RPC. The host writes commands
      # (+{"id", "type": "prompt", ...}+), pi answers each with
      # +{"type": "response", "command", "success", "data"|"error"}+, and
      # streams events (+agent_start+, +turn_*+, +message_update+,
      # +tool_execution_*+, +agent_end+) with no id.
      #
      # {Runner.run} does, for a +pi_rpc+ spec ({Session}):
      #
      # 1. +switch_session+ to the stored session file when the turn resumes
      #    one. A refusal (or +cancelled: true+) keeps pi's new session, which
      #    gets {ProtocolTurn#fallback_prompt} after a +session_reseeded+.
      # 2. +prompt+, with each image inline as base64. +success: true+ only
      #    means the prompt was accepted; the run ends at +agent_end+ (or
      #    +agent_settled+), never at the reply. +success: false+ fails the
      #    run; +disposition: "handled"+ (a command pi ran itself) ends it.
      # 3. +get_state+, for the session file to resume next time
      #    ({RunOutcome#session_id}).
      # 4. With a {SteerHandle} and +rpc+ steering (method +steer+), each
      #    steered message is sent as +{"type": "steer", "message"}+.
      # 5. On cancellation, +clear_queue+ and +abort+; the process is shut
      #    down if the run has not ended within
      #    {DriverSettings#cancel_grace_ms}.
      # 6. pi stays up after +agent_end+, so the driver always ends it, by
      #    the rules in {Driver}.
      #
      # == Dialogs
      #
      # pi's extensions ask the host questions (+extension_ui_request+ with
      # +method+ +confirm+, +select+, +input+ or +editor+). Each becomes a
      # +Cosmos::Llm::HumanInputRequest+ ({.ui_request}) answered by the
      # run's +input:+ callable, between +input_requested+ and
      # +input_resolved+ (or +input_failed+) events:
      #
      #   pi              request         default (when nobody can answer)
      #   confirm         confirmation    true
      #   select          choice          the first option
      #   input, editor   a string        the prefill, if any
      #
      # +input:+ gets the request and returns a +Cosmos::Llm::UserAnswer+, a
      # +Cosmos::Llm::HumanInputResponse+, or nil (nobody can answer). The
      # answer is checked against the request's schema. A question with no
      # answer and no default is answered +cancelled+. Without +input:+
      # every question gets its default, as open-design's host answers them.
      # A question's +timeout+ (milliseconds) applies to +input:+, and then
      # the default is used. +notify+, +setStatus+ and the other
      # fire-and-forget methods are not questions and pass through as +raw+.
      module PiRpc
        # Extension UI methods that expect no answer.
        FIRE_AND_FORGET = %w[notify setStatus setWidget setTitle set_editor_text].freeze

        module_function

        # The +HumanInputRequest+ for one +extension_ui_request+, or nil for
        # a method that asks nothing.
        #
        # @param v [Hash]
        # @return [Cosmos::Llm::HumanInputRequest, nil]
        # @example
        #   req = Cosmos::Llm::Backend::PiRpc.ui_request(
        #     'type' => 'extension_ui_request', 'id' => 'u1', 'method' => 'select',
        #     'title' => 'Allow?', 'options' => %w[Allow Block]
        #   )
        #   req.default # => "Allow"
        def ui_request(v)
          id = Normalize.str(v, 'id')
          method = Normalize.str(v, 'method')
          return nil unless id && method

          title = Normalize.str(v, 'title') || 'pi asks'
          timeout = Normalize.int(v, 'timeout')
          rest = { detail: v }
          rest.update(timeout_ms: timeout, on_timeout: :default) if timeout && !timeout.negative?
          case method
          when 'confirm'
            message = Normalize.str(v, 'message')
            prompt = message.nil? || message.empty? ? title : "#{title}\n\n#{message}"
            Cosmos::Llm::HumanInputRequest.confirmation(id, prompt, default: true, **rest)
          when 'select' then select_request(id, title, v['options'], rest)
          when 'input', 'editor'
            Cosmos::Llm::HumanInputRequest.form(id, title, { 'type' => 'string' },
                                                default: Normalize.str(v, 'prefill'), **rest)
          end
        end

        # @api private
        def select_request(id, title, options, rest)
          labels = Array(options).map do |o|
            o.is_a?(String) ? o : (Normalize.str(o, 'label') || Normalize.str(o, 'value') || '')
          end
          return Cosmos::Llm::HumanInputRequest.new(id: id, prompt: title, kind: :choice, **rest) if labels.empty?

          Cosmos::Llm::HumanInputRequest.choice(id, title, labels, default: labels.first, **rest)
        end

        # The +extension_ui_response+ for an answer (nil: cancelled).
        #
        # @return [Hash]
        def ui_response(id, method, answer)
          if method == 'confirm' && !answer.nil?
            { 'type' => 'extension_ui_response', 'id' => id, 'confirmed' => answer == true }
          elsif answer.nil?
            { 'type' => 'extension_ui_response', 'id' => id, 'cancelled' => true }
          else
            { 'type' => 'extension_ui_response', 'id' => id, 'value' => answer }
          end
        end

        # Settles a question: through +input+ when there is one, else (or
        # when it cannot answer) the default.
        #
        # @param input [#call, nil]
        # @param request [Cosmos::Llm::HumanInputRequest]
        # @param cancel [#cancelled?, nil]
        # @return [Cosmos::Llm::HumanInputResponse, Cosmos::Llm::InputError]
        def settle(input, request, cancel: nil)
          return no_one(request) unless input

          answer = ask(input, request, cancel)
          case answer
          when :cancelled then Cosmos::Llm::InputError.new(type: :interrupted)
          when :timed_out then request.timed_out
          when Cosmos::Llm::HumanInputResponse then answer
          when Cosmos::Llm::UserAnswer then from_answer(request, answer)
          when nil then no_one(request)
          else from_answer(request, Cosmos::Llm::UserAnswer.answered(answer))
          end
        end

        # @api private
        def from_answer(request, answer)
          case answer.type
          when :declined then Cosmos::Llm::InputError.new(type: :declined, reason: answer.reason)
          when :unavailable then no_one(request)
          else
            problem = Cosmos::Llm::HumanInput.validate_answer(request.schema, answer.values)
            return Cosmos::Llm::InputError.new(type: :invalid, message: problem) if problem

            Cosmos::Llm::HumanInputResponse.new(values: answer.values, responded_by: :user)
          end
        end

        # @api private
        def no_one(request)
          Cosmos::Llm::HumanInput::Resolver.new(available: false).settle(request)
        end

        # @api private
        def ask(input, request, cancel)
          limit = request.timeout_ms && (request.timeout_ms / 1000.0)
          return input.call(request) unless cancel || limit

          worker = Thread.new { input.call(request) }
          deadline = limit && (Driver.now + limit)
          until worker.join(Driver::POLL_SECONDS)
            return :cancelled if cancel&.cancelled?
            return :timed_out if deadline && Driver.now >= deadline
          end
          worker.value
        end

        # One turn on +pi --mode rpc+, start to finish.
        class Session
          Halt = Driver::Halt
          MIME = { '.jpg' => 'image/jpeg', '.jpeg' => 'image/jpeg', '.gif' => 'image/gif',
                   '.webp' => 'image/webp' }.freeze

          # Runs one turn. See {PiRpc}.
          #
          # @param inv [Invocation]
          # @param sink [#call]
          # @param input [#call, nil] answers pi's dialogs
          # @param steer [SteerHandle, nil] open while the run lasts, with +rpc+ steering
          # @return [RunOutcome]
          # @raise [ProtocolError] when the invocation carries no protocol
          #   turn, or an image cannot be read
          def self.run(inv, sink:, tool_names: ToolNameMap.builtin, emit_raw: false, cancel: nil, input: nil,
                       driver: DriverSettings.new, steer: nil)
            new(inv, sink: sink, tool_names: tool_names, emit_raw: emit_raw, cancel: cancel, input: input,
                     driver: driver, steer: steer).run
          end

          # @api private
          def initialize(inv, sink:, tool_names:, emit_raw:, cancel:, input:, driver:, steer:)
            @inv = inv
            @turn = inv.protocol or raise ProtocolError,
                                          "#{inv.backend}: a pi RPC invocation needs a protocol turn " \
                                          '(prompt_delivery [protocol])'
            @sink = sink
            @stream = PiStream.new(Emitter.new(backend: inv.backend, tool_names: tool_names, emit_raw: emit_raw))
            @settings = driver
            @cancel = cancel
            @input = input
            @steer = steer
            @steer_method = inv.steering.type == :rpc ? inv.steering.rpc_method : nil
            @steering = false
            @next_id = 0
            @pending = {}
            @stage = 'start'
            @resumed = nil
            @grace_until = nil
          end

          # @return [RunOutcome]
          def run
            @steer&.unsupported unless @steer_method
            @images = load_images
            @process = BackendProcess.spawn(@inv)
            @line = Driver::Line.new(@process, @settings, @cancel)
            halt = begin
              drive
              nil
            rescue Halt => e
              e
            end
            @steer&.close
            exit_info = Driver.finish_process(@process, @settings, halt, kill_on: %i[silent timed_out io])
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

          # The turn's images as pi's inline +{type: image, data, mimeType}+.
          def load_images
            @turn.images.map do |image|
              path = image.start_with?('/') ? image : File.join(@inv.cwd, image)
              bytes = begin
                File.binread(path)
              rescue SystemCallError => e
                raise ProtocolError, "could not read image #{path}: #{e.message}"
              end
              { 'type' => 'image', 'data' => [bytes].pack('m0'),
                'mimeType' => MIME.fetch(File.extname(path).downcase, 'image/png') }
            end
          end

          def drive
            switch_session if @turn.resume_session_id
            @stage = 'prompt'
            # A pi command, not one of our events.
            prompt = { 'type' => 'prompt' }
            prompt['message'] = prompt_text
            prompt['images'] = @images unless @images.empty?
            if @steer && @steer_method
              @steer.open
              @steering = true
            end
            r = command(prompt, :prompt, timed: false)
            unless r['success'] == true
              raise Halt.new(:protocol, "prompt rejected: #{Normalize.str(r, 'error') || 'no reason given'}")
            end

            @stream.handled if Normalize.str(r['data'], 'disposition') == 'handled'
            send_command({ 'type' => 'get_state' }, :state)
            @stage = 'the run'
            handle(@line.next(@grace_until, steer: steering), nil) until @stream.ended?
            flush
          end

          def steering = @steering ? @steer : nil

          def switch_session
            @stage = 'switch_session'
            r = command({ 'type' => 'switch_session', 'sessionPath' => @turn.resume_session_id }, :switch, timed: true)
            data = r['data']
            @resumed = r['success'] == true && !(data.is_a?(Hash) && data['cancelled'] == true)
          end

          def prompt_text
            return @turn.prompt unless @turn.fallback_prompt && @resumed == false

            @sink.call('type' => 'session_reseeded', 'backend' => @stream.backend, 'reasons' => ['resume_rejected'])
            @turn.fallback_prompt
          end

          def send_command(cmd, kind)
            @next_id += 1
            id = @next_id.to_s
            @pending[id] = kind
            @line.write(cmd.merge('id' => id))
            id
          end

          # Sends a command and handles everything until its response.
          def command(cmd, kind, timed:)
            id = send_command(cmd, kind)
            deadline = timed && @settings.request ? Driver.now + @settings.request : nil
            loop do
              wake = [deadline, @grace_until].compact.min
              r = handle(@line.next(wake, steer: kind == :prompt ? steering : nil), id)
              return r if r
              raise Halt, :timed_out if deadline && Driver.now >= deadline
            end
          end

          def handle(got, waiting)
            kind, value = got
            result = nil
            case kind
            when :msg then result = message(value, waiting)
            when :text then @stream.raw(value)
            when :eof then raise Halt, :eof
            when :silent then raise Halt, :silent
            when :cancel then cancel_run
            when :steer then value.each { |text| steer_send(text) }
            when :deadline then raise Halt, :cancelled if @grace_until && Driver.now >= @grace_until
            end
            flush
            result
          end

          def message(v, waiting)
            case Normalize.str(v, 'type')
            when 'response' then response(v, waiting)
            when 'extension_ui_request' then ui(v)
            else @stream.event(v)
            end
          end

          def response(v, waiting)
            id = v['id'].is_a?(Integer) ? v['id'].to_s : (Normalize.str(v, 'id') || '')
            if waiting == id
              @pending.delete(id)
              return v
            end
            if @pending.delete(id) == :state
              data = v['data']
              session = Normalize.str(data, 'sessionFile') || Normalize.str(data, 'sessionId')
              @stream.session_id = session if session
            else
              @stream.raw(v)
            end
            nil
          end

          def cancel_run
            return if @grace_until

            @stream.cancelling
            send_command({ 'type' => 'clear_queue' }, :other)
            send_command({ 'type' => 'abort' }, :other)
            @grace_until = Driver.now + @settings.cancel_grace
          end

          def steer_send(text)
            send_command({ 'type' => @steer_method, 'message' => text }, :other)
            flush
            @sink.call('type' => 'input_delivered', 'text' => text)
          end

          # Answers one dialog.
          def ui(v)
            req = PiRpc.ui_request(v)
            return @stream.raw(v) unless req

            flush
            @sink.call('type' => 'input_requested', 'request' => req.to_h)
            settled = PiRpc.settle(@input, req, cancel: @cancel)
            @line.touch
            answer = nil
            if settled.is_a?(Cosmos::Llm::HumanInputResponse)
              @sink.call('type' => 'input_resolved', 'request_id' => req.id, 'response' => settled.to_h)
              answer = settled.values
            else
              @sink.call('type' => 'input_failed', 'request_id' => req.id, 'error' => settled.to_h)
            end
            @line.write(PiRpc.ui_response(req.id, Normalize.str(v, 'method'), answer))
            nil
          end

          def flush = @stream.take.each { |e| @sink.call(e) }
        end
      end
    end
  end
end
