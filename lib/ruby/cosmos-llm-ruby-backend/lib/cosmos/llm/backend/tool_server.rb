# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'socket'
require 'cosmos/llm/backend'
require 'cosmos/llm/tool'

module Cosmos
  module Llm
    module Backend
      module Mcp
        # Our tools as an MCP server, for a foreign agent (lib/TODO/-1132).
        # Mirrors the Rust +mcp::ToolServer+. Needs the +cosmos-llm-tool+
        # gem: +require 'cosmos/llm/backend/tool_server'+.
        #
        # It serves +Cosmos::Llm::Tool::Definition+s over newline-delimited
        # JSON-RPC: +initialize+, +ping+, +tools/list+ and +tools/call+. Each
        # tool keeps its JSON Schema, and its effect, +idempotent+ and
        # +billable+ become MCP annotations ({.mcp_tool}), the inverse of
        # what the +cosmos-llm-mcp+ client reads.
        #
        # Every +tools/call+ goes through our approver, as a native call
        # would: a +Cosmos::Llm::ApprovalRequest+ with the tool's own preview
        # and hints, and +origin+ +{"type" => "served", "id" => backend}+.
        # The approver answers as {Approvals.decide} reads it (a +Decision+,
        # or +false+ / +:allow+ to run). One question is asked at a time; an
        # +allow_always+ grant covers later calls of this server; +abort+
        # refuses every later call and cancels +abort:+. Events go to
        # +events:+ in the +AgentEvent+ shape: +tool_call_ready+,
        # +approval_requested+, +approval_resolved+, +tool_started+,
        # +tool_finished+, with call ids +mcp_1+, +mcp_2+, ...
        #
        # @example
        #   server = Mcp::ToolServer.new([read_tool], approver: approver, backend: 'claude')
        #   handle = server.listen
        #   turn = Turn.new(prompt: 'go', cwd: dir, tools: handle.bundle(relay_path))
        #   redactor = handle.redactor(Cosmos::Llm::Observe::Redactor.builtin)
        class ToolServer
          # The MCP version answered when the client asks for none we know.
          MCP_PROTOCOL_VERSION = '2025-06-18'
          # The versions this server speaks.
          VERSIONS = ['2024-11-05', '2025-03-26', MCP_PROTOCOL_VERSION].freeze
          # The longest line read.
          MAX_LINE = 16 * 1024 * 1024
          # How long a connection has to present the token.
          AUTH_TIMEOUT = 10
          PARSE_ERROR = -32_700
          ABORTED = 'The run was aborted; this call was not made.'

          # @return [String] the server's name in the agent's config
          attr_reader :name
          # @return [String] the backend that calls it, for origins
          attr_reader :backend

          # @param tools [Cosmos::Llm::Tool::Registry, Array, Hash] the
          #   definitions to serve
          # @param approver [#call, nil] asked about every call; nil denies
          # @param backend [String]
          # @param name [String]
          # @param only [Array<String>, nil] serve only these
          # @param events [#call, nil] receives each event
          # @param abort [Cosmos::Llm::CancelToken, nil] cancelled when the
          #   approver aborts
          def initialize(tools, approver:, backend: '', name: 'cosmos', only: nil, events: nil, abort: nil)
            @tools = index(tools)
            @approver = approver
            @backend = backend.to_s
            @name = name.to_s
            @only = only&.map(&:to_s)
            @events = events
            @abort = abort
            @state = Mutex.new
            @asking = Mutex.new
            @emitting = Mutex.new
            @next_call = 0
            @grants = []
            @aborted = false
          end

          # Whether the approver aborted the run.
          def aborted? = @state.synchronize { @aborted }

          # @return [Array<String>] the names served, sorted
          def tool_names = @tools.keys.select { |n| tool(n) }.sort

          # @return [Array<Hash>] the served tools' +ToolSpec+s in the Rust
          #   serde shape, with their static hints (a bundle's +local_tools+)
          def specs
            tool_names.map do |n|
              t = tool(n)
              t.spec.to_h.merge('hints' => t.approval_hints({}).to_h)
            end
          end

          # One tool as MCP's +tools/list+ shows it.
          #
          # @param tool [Cosmos::Llm::Tool::Definition]
          # @return [Hash]
          def self.mcp_tool(tool)
            spec = tool.spec
            schema = JSON.parse(JSON.generate(tool.to_anthropic_schema))
            hints = tool.approval_hints({})
            out = { 'name' => spec.name.to_s, 'description' => spec.description,
                    'inputSchema' => schema['input_schema'],
                    'annotations' => { 'readOnlyHint' => spec.static_effect == :read_only,
                                       'destructiveHint' => hints.destructive ? true : false,
                                       'idempotentHint' => spec.idempotent } }
            out['_meta'] = { 'cosmos/billable' => true } if spec.billable
            out
          end

          # Serves one session until +input+ closes, then waits for the calls
          # in flight and closes +output+.
          #
          # @param input [IO]
          # @param output [IO]
          # @return [nil]
          def serve(input, output)
            writer = Mutex.new
            reply = lambda do |message|
              writer.synchronize do
                output.write("#{JSON.generate(message)}\n")
                output.flush
              end
            rescue IOError, SystemCallError
              nil
            end
            calls = []
            while (line = read_line(input))
              next if line.strip.empty?

              msg = begin
                JSON.parse(line)
              rescue JSON::ParserError
                reply.call(JsonRpc.error_response(nil, PARSE_ERROR, 'parse error'))
                next
              end
              calls << dispatch(msg, reply) if msg.is_a?(Hash)
            end
            calls.compact.each(&:join)
            nil
          ensure
            begin
              output.close_write if output.respond_to?(:close_write)
            rescue IOError, SystemCallError
              nil
            end
          end

          # Binds a loopback socket with a fresh token and serves each
          # connection that presents it.
          #
          # @return [ServerHandle]
          def listen
            listener = TCPServer.new('127.0.0.1', 0)
            token = SecureRandom.hex(32)
            sessions = []
            accept = Thread.new do
              loop do
                sock = listener.accept
                sessions << Thread.new(sock) { |s| session(s, token) }
              end
            rescue IOError, SystemCallError
              nil
            end
            ServerHandle.new(addr: "127.0.0.1:#{listener.addr[1]}", token: token, name: @name, specs: specs,
                             listener: listener, threads: [accept, sessions])
          end

          private

          def index(tools)
            list = case tools
                   when Hash then tools.values
                   when Array then tools
                   else tools.respond_to?(:all) ? tools.all : Array(tools)
                   end
            list.to_h { |t| [t.name.to_s, t] }
          end

          def tool(name)
            return nil if @only && !@only.include?(name.to_s)

            @tools[name.to_s]
          end

          def session(sock, token)
            ready = sock.wait_readable(AUTH_TIMEOUT)
            line = ready && sock.gets("\n", 1024)
            return unless line&.end_with?("\n") && same?(line.strip, token)

            serve(sock, sock)
          rescue IOError, SystemCallError
            nil
          ensure
            sock.close unless sock.closed?
          end

          def same?(given, expected)
            return false unless given.bytesize == expected.bytesize

            given.bytes.zip(expected.bytes).reduce(0) { |acc, (x, y)| acc | (x ^ y) }.zero?
          end

          def read_line(input)
            line = input.gets("\n", MAX_LINE)
            line&.chomp
          rescue IOError, SystemCallError
            nil
          end

          # Answers one message; a +tools/call+ runs on its own thread.
          def dispatch(msg, reply)
            id = msg['id']
            method = msg['method']
            if method.is_a?(String) && !id.nil?
              params = msg['params'].is_a?(Hash) ? msg['params'] : {}
              return Thread.new { reply.call(call(id, params)) } if method == 'tools/call'

              reply.call(answer(id, method, params))
            elsif !id.nil? && !msg.key?('result') && !msg.key?('error')
              reply.call(JsonRpc.error_response(id, JsonRpc::INVALID_REQUEST, 'no method'))
            end
            # A notification (notifications/initialized, a cancel): nothing to answer.
            nil
          end

          def answer(id, method, params)
            case method
            when 'initialize'
              asked = params['protocolVersion']
              version = VERSIONS.include?(asked) ? asked : MCP_PROTOCOL_VERSION
              tools = { 'tools' => { 'listChanged' => false } }
              JsonRpc.response(id, { 'protocolVersion' => version, 'capabilities' => tools,
                                     'serverInfo' => { 'name' => @name, 'version' => VERSION } })
            when 'ping' then JsonRpc.response(id, {})
            when 'tools/list' then JsonRpc.response(id, { 'tools' => tool_names.map do |n|
              self.class.mcp_tool(tool(n))
            end })
            else JsonRpc.error_response(id, JsonRpc::METHOD_NOT_FOUND, "method not found: #{method}")
            end
          end

          def call(id, params)
            name = params['name']
            unless name.is_a?(String)
              return JsonRpc.error_response(id, JsonRpc::INVALID_PARAMS,
                                            'tools/call needs a name')
            end

            t = tool(name)
            return JsonRpc.error_response(id, JsonRpc::INVALID_PARAMS, "unknown tool: #{name}") unless t

            input = params['arguments'].is_a?(Hash) ? params['arguments'] : {}
            text, is_error = run(t, input)
            JsonRpc.response(id, { 'content' => [{ 'type' => 'text', 'text' => text }], 'isError' => is_error })
          end

          def run(tool, input)
            call_id = @state.synchronize { "mcp_#{@next_call += 1}" }
            origin = { 'type' => 'served', 'id' => @backend }
            emit('type' => 'tool_call_ready', 'call_id' => call_id, 'name' => tool.name.to_s, 'input' => input,
                 'origin' => origin)
            refused = approve(tool, call_id, input, origin)
            text, is_error = refused ? [refused, true] : execute(tool, call_id, input)
            emit('type' => 'tool_finished', 'call_id' => call_id,
                 'result' => Normalize.outcome(text, is_error: is_error))
            [text, is_error]
          end

          def execute(tool, call_id, input)
            emit('type' => 'tool_started', 'call_id' => call_id)
            outcome = tool.call_outcome(input)
            [outcome.text, outcome.is_error ? true : false]
          rescue Cosmos::Llm::InputRequiredError
            ['This tool needs an answer from a person, which a call through MCP cannot ask for.', true]
          rescue Cosmos::Llm::CancelledError
            ['The call was cancelled.', true]
          end

          # nil to run the call, or the text it answers instead.
          def approve(tool, call_id, input, origin)
            # One question at a time, as in our own loop.
            @asking.synchronize do
              hints = tool.approval_hints(input)
              @state.synchronize do
                return ABORTED if @aborted
                return nil if @grants.any? { |g| g.covers?(tool.name.to_s, input, hints) }
              end
              req = Cosmos::Llm::ApprovalRequest.new(call_id: call_id, tool: tool.name.to_s, input: input,
                                                     preview: tool.approval_preview(input), hints: hints,
                                                     origin: origin)
              emit('type' => 'approval_requested', 'request' => req.to_h)
              decision = Approvals.decide(@approver, req)
              emit('type' => 'approval_resolved', 'call_id' => call_id, 'decision' => decision.to_h)
              settle(decision)
            end
          end

          def settle(decision)
            case decision.type
            when :allow then nil
            when :allow_always
              @state.synchronize { @grants << decision.scope }
              nil
            when :deny then Driver.denial_text(decision.reason)
            else
              @state.synchronize { @aborted = true }
              @abort&.cancel
              'User aborted the run.'
            end
          end

          def emit(event)
            return unless @events

            @emitting.synchronize { @events.call(event) }
          end
        end

        # A listening {ToolServer}: its loopback address and token, and the
        # bundle entry for its relay. {#close} stops it.
        class ServerHandle
          # @return [String] +"127.0.0.1:<port>"+
          attr_reader :addr
          # @return [String] the per-run bearer token: register it with the
          #   trace redactor ({#redactor})
          attr_reader :token
          # @return [Array<Hash>] the served tools' specs
          attr_reader :specs

          # @api private
          def initialize(addr:, token:, name:, specs:, listener:, threads:)
            @addr = addr
            @token = token
            @name = name
            @specs = specs
            @listener = listener
            @threads = threads
          end

          # The bundle entry for this server: the relay (+program+, with
          # +args+) told where to connect and which token to present.
          #
          # @param program [String] +exe/cosmos-llm-mcp-relay+, or a wrapper
          # @return [McpServerSpec]
          def entry(program, args: [])
            McpServerSpec.stdio(@name, program, args: args, env: { ADDR_ENV => @addr, TOKEN_ENV => @token },
                                                host: true)
          end

          # A bundle with {#entry} and the served tools' specs.
          #
          # @return [ToolBundle]
          def bundle(program, args: [])
            ToolBundle.new(mcp_servers: [entry(program, args: args)], local_tools: @specs)
          end

          # +redactor+ with the token added (an +Observe::Redactor+, or
          # anything with +with_secret(kind, secret)+).
          #
          # @return [Object]
          def redactor(redactor) = redactor.with_secret('mcp_token', @token)

          # The relay this gem ships.
          #
          # @return [String]
          def self.relay_path = File.expand_path('../../../../exe/cosmos-llm-mcp-relay', __dir__)

          # Stops listening and ends the sessions.
          def close
            @listener.close unless @listener.closed?
            accept, sessions = @threads
            accept.join(1)
            sessions.each { |t| t.join(1) || t.kill }
            nil
          end
        end
      end
    end
  end
end
