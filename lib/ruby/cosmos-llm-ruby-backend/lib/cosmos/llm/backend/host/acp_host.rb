# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # Serving a Ruby agent to an editor or an agent host. See host.rb.
      module Host
        # A Ruby agent as an Agent Client Protocol agent: an editor starts
        # it and speaks JSON-RPC on its stdin and stdout. Mirrors agent-core's
        # +host::acp::serve_acp+, on a {Host} agent instead of a core.
        #
        #   editor sends                     we do
        #   initialize                       declare loadSession and image and embedded-context prompts
        #   session/new                      start a session in cwd and return its id
        #   session/load                     resume that id, replay its history as user/agent
        #                                    message chunks; an unknown id is an error, so the
        #                                    editor falls back to session/new
        #   session/prompt                   run the prompt; the response waits for the end and
        #                                    carries its stopReason and usage
        #   session/cancel                   cancel the prompt; it then ends cancelled
        #   session/set_model,               the session's model=, when it has one
        #   session/set_config_option model
        #
        # Our events go out as +session/update+ notifications
        # ({Acp::Server::UpdateEncoder}).
        #
        # == Questions
        #
        # Approvals are the editor's to give: the session's approver call
        # becomes a +session/request_permission+ with +allow_once+,
        # +allow_always+ and +reject_once+, and waits for the answer
        # ({Acp::Server.approval_decision}; a cancelled request aborts). A
        # question (+ask+) that is a choice or a confirmation is a permission
        # request too, one option per answer plus +decline+
        # ({Acp::Server.input_question}); a form has no ACP shape and is
        # answered +unavailable+, so its default applies.
        #
        # One session runs at a time; a second +session/new+ or
        # +session/load+ closes the first. The editor's +mcpServers+ are
        # passed on in {HostRequest#mcp_servers}.
        class AcpHost
          ACP_PROTOCOL_VERSION = 1
          PARSE_ERROR = -32_700

          # One open session.
          # @api private
          Active = Struct.new(:id, :session, :encoder, :prompt_id, :thread, :cancel)

          # @param agent [#call] the factory
          # @param input [IO]
          # @param output [IO]
          # @param agent_name [String]
          # @param agent_version [String]
          # @param default_cwd [String, nil] for a +session/new+ with no cwd
          def initialize(agent, input:, output:, agent_name: 'cosmos-llm', agent_version: VERSION, default_cwd: nil)
            @agent = agent
            @input = input
            @out = Writer.new(output)
            @agent_name = agent_name
            @agent_version = agent_version
            @default_cwd = default_cwd
            @lock = Mutex.new
            @active = nil
            @next_id = 0
            @pending = {}
          end

          # Serves until the input closes, then cancels a running prompt and
          # waits for it.
          #
          # @return [nil]
          def run
            while (line = @input.gets)
              on_line(line)
            end
            close_active
            nil
          end

          private

          def on_line(line)
            return if line.strip.empty?

            msg = parse(line)
            return @out.write(JsonRpc.error_response(nil, PARSE_ERROR, 'parse error')) if msg == :invalid

            kind, *rest = JsonRpc.parse(msg)
            case kind
            when :request
              id, method, params = rest
              answer = on_request(method, params.is_a?(Hash) ? params : {}, id)
              reply(id, answer) if answer
            when :notification
              method, params = rest
              cancel(params) if method == 'session/cancel'
            when :response then on_response(*rest)
            end
          end

          def parse(line)
            JSON.parse(line)
          rescue JSON::ParserError
            :invalid
          end

          def reply(id, answer)
            ok, value = answer
            @out.write(ok ? JsonRpc.response(id, value) : JsonRpc.error_response(id, value.code, value.message))
          end

          def err(code, message) = [false, JsonRpc::Error.new(code: code, message: message)]

          def on_request(method, params, id)
            case method
            when 'initialize'
              [true, { 'protocolVersion' => ACP_PROTOCOL_VERSION,
                       'agentCapabilities' => {
                         'loadSession' => true,
                         'promptCapabilities' => { 'image' => true, 'audio' => false, 'embeddedContext' => true },
                         'mcpCapabilities' => { 'http' => false, 'sse' => false }
                       },
                       'agentInfo' => { 'name' => @agent_name, 'version' => @agent_version }, 'authMethods' => [] }]
            when 'authenticate' then [true, {}]
            when 'session/new', 'session/load' then open_session(method, params)
            when 'session/prompt' then prompt(params, id)
            when 'session/set_model' then set_model(params, params['modelId'])
            when 'session/set_config_option'
              unless params['configId'] == 'model'
                return err(JsonRpc::INVALID_PARAMS,
                           'only the model option can be set')
              end

              set_model(params, params['value'])
            else err(JsonRpc::METHOD_NOT_FOUND, "#{method} is not offered by this agent")
            end
          end

          def session?(params) = @active && params['sessionId'] == @active.id

          def open_session(method, params)
            cwd = params['cwd'] || @default_cwd
            return err(JsonRpc::INVALID_PARAMS, 'no cwd') unless cwd

            loading = method == 'session/load'
            return err(JsonRpc::INVALID_PARAMS, 'no sessionId') if loading && !params['sessionId']

            request = HostRequest.new(cwd: cwd, resume: loading ? params['sessionId'] : nil,
                                      mcp_servers: Array(params['mcpServers']))
            close_active
            session = start(request)
            return session if session.is_a?(Array)

            @active = Active.new(session.id.to_s, session, Acp::Server::UpdateEncoder.new)
            return [true, { 'sessionId' => @active.id }] unless loading

            replay(session)
            [true, nil]
          end

          # The agent's session, or the error answer.
          def start(request)
            @agent.call(request)
          rescue NoSuchSession => e
            err(JsonRpc::INVALID_PARAMS, e.message)
          rescue StandardError => e
            err(JsonRpc::INTERNAL_ERROR, e.message)
          end

          def replay(session)
            Array(session.respond_to?(:history) ? session.history : []).each do |m|
              kind = { user: 'user_message_chunk', assistant: 'agent_message_chunk' }[m.role]
              text = Host.text_of(m)
              update('sessionUpdate' => kind, 'content' => { 'type' => 'text', 'text' => text }) if kind && !text.empty?
            end
          end

          def set_model(params, model)
            return err(JsonRpc::INVALID_PARAMS, 'unknown sessionId') unless session?(params)
            return err(JsonRpc::INVALID_PARAMS, 'no modelId') unless model.is_a?(String)
            unless @active.session.respond_to?(:model=)
              return err(JsonRpc::METHOD_NOT_FOUND, 'this agent cannot change its model')
            end

            @active.session.model = model
            [true, {}]
          end

          def prompt(params, id)
            return err(JsonRpc::INVALID_PARAMS, 'unknown sessionId') unless session?(params)

            a = @active
            return err(JsonRpc::INVALID_REQUEST, 'a prompt is already running in this session') if a.prompt_id

            blocks = Host.blocks_of(Array(params['prompt']))
            return err(JsonRpc::INVALID_PARAMS, 'the prompt has no content') if blocks.empty?

            a.encoder.begin_prompt
            a.prompt_id = id
            a.cancel = Cosmos::Llm::CancelToken.new
            a.thread = Thread.new { run_prompt(a, blocks) }
            nil
          end

          # Runs one prompt on its own thread and answers it.
          def run_prompt(active, blocks)
            sink = EventSink.new { |e| active.encoder.encode(e).each { |u| update(u, active) } }
            finish = begin
              active.session.prompt(blocks, events: sink, approver: ->(req) { approve(active, req) },
                                            ask: ->(req) { ask(active, req) }, cancel: active.cancel)
            rescue StandardError => e
              Finish.new(reason: nil, error: e.message)
            end
            answer_prompt(active, finish)
          end

          def answer_prompt(active, finish)
            id = active.prompt_id
            active.prompt_id = nil
            active.encoder.add_usage(finish.usage) if finish.usage && !active.encoder.usage
            stop = Acp::Server.stop_reason(finish.reason)
            if stop
              result = { 'stopReason' => stop }
              usage = active.encoder.usage
              result['usage'] = usage if usage
              @out.write(JsonRpc.response(id, result))
            else
              @out.write(JsonRpc.error_response(id, JsonRpc::INTERNAL_ERROR, finish.error || 'the run failed'))
            end
          end

          def update(update, active = @active)
            return unless active

            @out.write(JsonRpc.notification('session/update', { 'sessionId' => active.id, 'update' => update }))
          end

          # Puts a request to the editor and waits for its answer (a
          # {Acp::PermissionOutcome}); +:cancelled+ when the prompt is
          # cancelled first.
          def request_permission(active, params)
            box = Thread::Queue.new
            id = @lock.synchronize do
              # Checked under the lock {#release_pending} takes, so a cancel
              # never misses a request.
              next nil if active.cancel.cancelled?

              @next_id += 1
              @pending[@next_id] = box
              @next_id
            end
            return Acp::PermissionOutcome.cancelled unless id

            @out.write(JsonRpc.request(id, 'session/request_permission', params))
            box.pop
          end

          def approve(active, req)
            outcome = request_permission(active, Acp::Server.approval_params(active.id, req))
            Acp::Server.approval_decision(outcome, req.tool)
          end

          def ask(active, req)
            q = Acp::Server.input_question(active.id, req)
            return Cosmos::Llm::UserAnswer.new(type: :unavailable) unless q

            q.answer(request_permission(active, q.params))
          end

          def on_response(id, result, error)
            box = @lock.synchronize { @pending.delete(id) }
            box&.push(error ? Acp::PermissionOutcome.cancelled : Acp::PermissionOutcome.from_wire(result))
          end

          def cancel(params)
            return unless session?(params) && @active.prompt_id

            @active.cancel.cancel
            release_pending
          end

          def release_pending
            boxes = @lock.synchronize do
              all = @pending.values
              @pending.clear
              all
            end
            boxes.each { |b| b.push(Acp::PermissionOutcome.cancelled) }
          end

          def close_active
            a = @active
            return unless a

            @active = nil
            if a.thread
              a.cancel.cancel
              release_pending
              a.thread.join
            end
            a.session.close if a.session.respond_to?(:close)
          end
        end

        # An +#<<+ sink that calls a block for each event, from any thread.
        # @api private
        class EventSink
          def initialize(&block)
            @block = block
            @lock = Mutex.new
          end

          def <<(event)
            @lock.synchronize { @block.call(event) }
            self
          end
        end

        module_function

        # ACP prompt blocks as our content blocks: text, images (inline or
        # by URI), and resource links and embedded resources as text.
        #
        # @param prompt [Array<Hash>]
        # @return [Array<Cosmos::Llm::Block>]
        def blocks_of(prompt)
          b = Cosmos::Llm::Block
          prompt.filter_map do |block|
            next unless block.is_a?(Hash)

            case block['type']
            when 'text' then b::Text.new(text: block['text'].to_s)
            when 'image'
              if block['data']
                b::Image.new(source: b::Source.base64(block['mimeType'] || 'image/png', block['data']))
              elsif block['uri']
                b::Image.url(block['uri'])
              end
            when 'resource_link' then b::Text.new(text: "[#{block['name'] || block['uri']}](#{block['uri']})")
            when 'resource'
              r = block['resource'].is_a?(Hash) ? block['resource'] : {}
              text = r['text'] ? "<resource uri=\"#{r['uri']}\">\n#{r['text']}\n</resource>" : "[resource](#{r['uri']})"
              b::Text.new(text: text)
            end
          end
        end
      end
    end
  end
end
