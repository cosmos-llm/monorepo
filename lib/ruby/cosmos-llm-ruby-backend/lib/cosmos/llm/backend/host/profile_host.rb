# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      module Host
        # open-design's JSONL agent-host profile, served on a {Host} agent.
        # Mirrors agent-core's +host::profile::serve_profile+. Every line is
        # one JSON object with +v: 1+ and a +type+.
        #
        # Host to agent ({ProfileCommand}):
        #
        # - +execute+ starts the one run this process serves; a second is
        #   refused (+DSH_PROFILE_BUSY+).
        # - +cancel+ cancels it. A cancel that arrives before its +execute+ is
        #   remembered, and that +execute+ ends +cancelled+ at once.
        # - +probe+ answers with the +probe+ identity frame.
        #
        # Agent to host ({ProfileFrame}): +ready+ first, then for the run
        # +session+, +text+, +thinking+, +tool_call+ (arguments as a JSON
        # string), +tool_result+, +usage+, and one +result+ whose +status+
        # is +completed+, +cancelled+ or +failed+; the server returns after
        # it. A line that is not a valid command gets +protocol_error+.
        #
        # The host cannot answer questions mid-run, so approvals are denied
        # ({NON_INTERACTIVE_DENIAL}) and questions are answered
        # +unavailable+, so their default applies.
        class ProfileHost
          # @param agent [#call] the factory
          # @param input [IO]
          # @param output [IO]
          # @param plugin_version [String] in the identity frames
          # @param runtime [String] in the identity frames
          # @param default_provider [String] for +usage+ frames when +execute+ names none
          def initialize(agent, input:, output:, plugin_version: VERSION, runtime: OPEN_DESIGN_RUNTIME,
                         default_provider: '')
            @agent = agent
            @input = input
            @out = Writer.new(output)
            @plugin_version = plugin_version
            @runtime = runtime
            @default_provider = default_provider
            @early_cancels = []
            @run = nil
          end

          # The +probe+ frame.
          #
          # @return [ProfileFrame]
          def probe_frame = ProfileFrame.identity(:probe, plugin_version: @plugin_version, runtime: @runtime)

          # Serves until the run's +result+, or until the input closes with
          # no run.
          #
          # @return [nil]
          def run
            write(ProfileFrame.identity(:ready, plugin_version: @plugin_version, runtime: @runtime))
            @queue = Thread::Queue.new
            reader = Thread.new do
              while (line = @input.gets)
                @queue << [:line, line]
              end
              @queue << [:eof]
            end
            input_open = true
            loop do
              kind, value = @queue.pop
              case kind
              when :line then break if command(value) == :done
              when :eof
                input_open = false
                break unless @run
              when :done then break
              end
              break if !input_open && !@run
            end
            @run&.thread&.join
            reader.kill
            nil
          end

          private

          # One run.
          # @api private
          Run = Struct.new(:request_id, :session, :provider, :cancel, :thread, :tools, :turn_text, :last_error,
                           :cancelled, :usage_sent)

          def write(frame) = @out.write(frame.to_line)

          def frame(type, **fields) = write(ProfileFrame.new(type: type, fields: fields))

          def command(line)
            return if line.strip.empty?

            cmd = parse(line)
            unless cmd
              return frame(:protocol_error, request_id: @run&.request_id, code: 'DSH_PROFILE_INVALID_COMMAND',
                                            message: 'the host sent an invalid profile command')
            end

            case cmd.type
            when :probe then write(probe_frame)
            when :cancel then cancel(cmd.request_id)
            when :execute then execute(cmd)
            end
          end

          def parse(line)
            ProfileCommand.from_h(JSON.parse(line))
          rescue JSON::ParserError, ArgumentError, KeyError
            nil
          end

          def cancel(request_id)
            if @run && @run.request_id == request_id
              @run.cancelled = true
              @run.cancel.cancel
            else
              @early_cancels << request_id
            end
            nil
          end

          def execute(cmd)
            if @run
              return frame(:protocol_error, request_id: cmd.request_id, code: 'DSH_PROFILE_BUSY',
                                            message: 'this profile process accepts exactly one execute command')
            end
            resuming = !cmd.resume_session_id.nil?
            if @early_cancels.delete(cmd.request_id)
              frame(:result, request_id: cmd.request_id, status: 'cancelled', session_id: cmd.resume_session_id.to_s,
                             resume_rejected: false)
              return :done
            end
            request = HostRequest.new(cwd: cmd.cwd, resume: cmd.resume_session_id, model: cmd.model&.fetch('id'),
                                      provider: cmd.model&.fetch('provider'),
                                      reasoning_effort: cmd.reasoning_effort, mcp_servers: cmd.mcp_servers)
            session = start(cmd, request)
            return :done unless session

            frame(:session, request_id: cmd.request_id, session_id: session.id.to_s, resumed: resuming)
            provider = cmd.model&.fetch('provider') || @default_provider
            @run = Run.new(cmd.request_id, session, provider, Cosmos::Llm::CancelToken.new, nil, {}, +'', nil, false,
                           false)
            @run.thread = Thread.new(@run, Host.blocks_of([{ 'type' => 'text', 'text' => cmd.prompt }])) do |r, blocks|
              run_prompt(r, blocks)
            end
            nil
          end

          # The agent's session, or nil after a failed +result+.
          def start(cmd, request)
            @agent.call(request)
          rescue StandardError => e
            resuming = !cmd.resume_session_id.nil?
            code = resuming ? 'DSH_PROFILE_RESUME_REJECTED' : 'DSH_PROFILE_SESSION_CREATE_FAILED'
            frame(:result, request_id: cmd.request_id, status: 'failed', session_id: cmd.resume_session_id.to_s,
                           resume_rejected: resuming, error: { 'code' => code, 'message' => e.message })
            nil
          end

          def run_prompt(run, blocks)
            sink = EventSink.new { |e| on_event(run, e) }
            denied = ->(_) { Cosmos::Llm::Decision.deny(NON_INTERACTIVE_DENIAL) }
            nobody = ->(_) { Cosmos::Llm::UserAnswer.new(type: :unavailable) }
            finish = begin
              run.session.prompt(blocks, events: sink, approver: denied, ask: nobody, cancel: run.cancel)
            rescue StandardError => e
              Finish.new(reason: nil, error: e.message)
            end
            result(run, finish)
          ensure
            run.session.close if run.session.respond_to?(:close)
            @queue << [:done]
          end

          def on_event(run, event)
            e = event.transform_keys(&:to_s)
            rid = run.request_id
            case e['type']
            when 'turn_started' then run.turn_text = +''
            when 'text_delta'
              return if e['text'].to_s.empty?

              run.turn_text << e['text']
              frame(:text, request_id: rid, content: e['text'])
            when 'thinking_delta'
              frame(:thinking, request_id: rid, content: e['text']) unless e['text'].to_s.empty?
            when 'tool_call_ready'
              run.tools[e['call_id']] = e['name']
              frame(:tool_call, request_id: rid, call_id: e['call_id'], name: e['name'],
                                arguments: Normalize.json(e['input'] || {}))
            when 'tool_finished'
              r = e['result'] || {}
              text = Array(r['content']).filter_map { |b| b['text'] if b.is_a?(Hash) && b['type'] == 'text' }.join
              frame(:tool_result, request_id: rid, call_id: e['call_id'], name: run.tools.fetch(e['call_id'], 'tool'),
                                  output: text, is_error: r['is_error'] ? true : false)
            when 'usage' then usage(run, e['turn'] || {})
            when 'error' then run.last_error = e['message']
            end
          end

          def usage(run, counters)
            run.usage_sent = true
            c = counters.transform_keys(&:to_s)
            read = c['cache_read_tokens'].to_i
            write_tokens = c['cache_write_tokens'].to_i
            frame(:usage, request_id: run.request_id, provider: run.provider, model: run.session.model.to_s,
                          input_tokens: c['prompt_tokens'].to_i, output_tokens: c['completion_tokens'].to_i,
                          cache_read_tokens: read.positive? ? read : nil,
                          cache_write_tokens: write_tokens.positive? ? write_tokens : nil)
          end

          def result(run, finish)
            usage(run, finish.usage) if finish.usage && !run.usage_sent
            status, error = case finish.reason
                            when :finished, :steps, :budget, :timed_out then ['completed', nil]
                            when :interrupted, :aborted then ['cancelled', nil]
                            else
                              message = finish.error || run.last_error || 'the run failed'
                              ['failed', { 'code' => 'DSH_PROFILE_TURN_FAILED', 'message' => message }]
                            end
            status = 'cancelled' if run.cancelled && status != 'failed'
            frame(:result, request_id: run.request_id, status: status, session_id: run.session.id.to_s,
                           output: run.turn_text.empty? ? nil : run.turn_text, stop_reason: finish.reason&.to_s,
                           resume_rejected: false, error: error)
          end
        end
      end
    end
  end
end
