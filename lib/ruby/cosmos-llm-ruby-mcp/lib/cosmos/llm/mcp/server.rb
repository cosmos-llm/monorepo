# frozen_string_literal: true

require 'monitor'
require 'cosmos/llm'
require 'cosmos/llm/tool'

module Cosmos
  module Llm
    module MCP
      # An MCP server whose tools a chat can use. Declare one as a class, or
      # build one with {MCP.connect} or +Server.new(command:|url:, ...)+.
      #
      # **Connecting is lazy.** Nothing starts until {#tools}, {#call} or
      # {#connect!} needs the server. {#tools} lists the server's tools once
      # per connection (again after +notifications/tools/list_changed+) and
      # returns them as +Cosmos::Llm::Tool::Definition+s, so a server is a
      # toolset: +chat.with_toolset(:github, server)+ offers its tools on
      # every request.
      #
      # **Outages.** When the server cannot be reached, or exits, {#tools}
      # returns no tools, a +mcp_server+ event (status +:outage+) is sent,
      # and the server is left alone for +backoff+ seconds (or the
      # +Retry-After+ it sent); the chat goes on without it. A call that
      # fails becomes an error result the model can read. A declared tool
      # the server lacks is not an outage: {MissingToolError} is raised.
      #
      # **Mapping.** Each tool keeps the server's JSON Schema. Its MCP
      # annotations set the tool gem's +effect+ (+readOnlyHint+ is
      # +:read_only+), +idempotent+ and +billable+ (+_meta["cosmos/billable"]+).
      # A tool that is not read-only and not marked +destructiveHint: false+
      # requires approval by default ({ToolInfo#destructive?}). Results are
      # external text, fenced as {Untrusted} content unless the server is
      # +trusted+.
      #
      # @example A server class
      #   class GitHub < Cosmos::Llm::MCP::Server
      #     command 'github-mcp-server', 'stdio', env: { 'GITHUB_TOKEN' => ENV.fetch('GITHUB_TOKEN') }
      #     only :search_issues, :get_issue, :create_issue
      #     prefix 'gh_'
      #     tool :create_issue, as: :open_issue, fixed_arguments: { owner: 'acme', repo: 'web' }
      #   end
      #
      #   chat.with_toolset(:github, GitHub.new).ask('Any open issues about login?')
      #
      # @example One call, no model
      #   GitHub.new.call(:search_issues, query: 'login').text
      class Server
        # Errors that make an outage rather than raise from {#tools}.
        OUTAGES = [ConnectionError, ProtocolError, RpcError].freeze

        # How approvals are decided by default: ask for destructive tools.
        APPROVALS = %i[destructive always never].freeze

        # Characters a tool name may hold on every provider.
        NAME_PATTERN = /[^a-zA-Z0-9_-]/

        DEFAULTS = {
          only: [], except: [], prefix: '', tools: {}, requires_approval: :destructive, trusted: false,
          timeout: Session::DEFAULT_TIMEOUT, backoff: 60, egress_policy: nil, on_progress: nil, on_log: nil,
          client_info: nil
        }.freeze
        private_constant :DEFAULTS

        class << self
          # The settings the class DSL gathered, its superclass's first.
          #
          # @return [Hash]
          def config
            inherited = superclass.respond_to?(:config) ? superclass.config : DEFAULTS
            inherited.merge(@config || {})
          end

          # A stdio server: the command to run (no shell).
          #
          # @param program [String]
          # @param args [Array<String>]
          # @param env [Hash]
          # @param cwd [String, nil]
          # @return [void]
          def command(program, *args, env: {}, cwd: nil)
            set(transport: { type: :stdio, command: program, args: args, env: env, cwd: cwd })
          end

          # A Streamable HTTP server.
          #
          # @param endpoint [String]
          # @param headers [Hash]
          # @param bearer [String, #call, nil]
          # @param connection [#request, nil]
          # @return [void]
          def url(endpoint, headers: {}, bearer: nil, connection: nil)
            set(transport: { type: :http, url: endpoint, headers: headers, bearer: bearer, connection: connection })
          end

          # A transport of your own (see {Transport}), or a block that builds
          # a fresh one for each connection.
          #
          # @return [void]
          def transport(object = nil, &factory) = set(transport: factory || object)

          # The name used in events, tool sources and messages (default: the
          # class name in snake case).
          #
          # @return [void]
          def server_name(name) = set(name: name.to_s)

          # Offers only these tools (server names).
          #
          # @return [void]
          def only(*names) = set(only: names.flatten.map(&:to_s))

          # Leaves these tools out (server names).
          #
          # @return [void]
          def except(*names) = set(except: names.flatten.map(&:to_s))

          # Puts +prefix+ before every offered tool's name.
          #
          # @return [void]
          def prefix(prefix) = set(prefix: prefix.to_s)

          # Settings for one tool, by its server name.
          #
          # @param name [Symbol, String]
          # @param as [Symbol, String, nil] the name to offer it under (no prefix added)
          # @param fixed_arguments [Hash] sent on every call, and left out of
          #   the schema the model sees
          # @param requires_approval [Boolean, nil] overrides the server's rule
          # @param description [String, nil] replaces the server's description
          # @return [void]
          def tool(name, as: nil, fixed_arguments: {}, requires_approval: nil, description: nil)
            override = { as: as&.to_s, fixed_arguments: fixed_arguments, requires_approval: requires_approval,
                         description: description }.compact
            set(tools: config[:tools].merge(name.to_s => override))
          end

          # When calls need approval: +:destructive+ (the default),
          # +true+/+:always+, +false+/+:never+, or a block given the
          # {ToolInfo}.
          #
          # @return [void]
          def requires_approval(policy = true, &block) # rubocop:disable Style/OptionalBooleanParameter
            set(requires_approval: block || policy)
          end

          # Results are not fenced as untrusted content. For servers you run.
          #
          # @return [void]
          def trusted(yes = true) = set(trusted: yes) # rubocop:disable Style/OptionalBooleanParameter

          # Seconds each request may take.
          #
          # @return [void]
          def timeout(seconds) = set(timeout: seconds)

          # Seconds an unreachable server is left alone.
          #
          # @return [void]
          def backoff(seconds) = set(backoff: seconds)

          # The egress policy an HTTP server's endpoint is checked against.
          #
          # @return [void]
          def egress_policy(policy) = set(egress_policy: policy)

          # A block given +(tool_name, Progress)+ for every progress
          # notification of a call the model made.
          #
          # @return [void]
          def on_progress(&block) = set(on_progress: block)

          # A block given the params of each +notifications/message+ (the
          # server's log lines).
          #
          # @return [void]
          def on_log(&block) = set(on_log: block)

          private

          def set(**values)
            @config = (@config || {}).merge(values)
            nil
          end
        end

        # @return [String]
        attr_reader :name

        # @param options [Hash] any class DSL setting, as a keyword
        #   (+only:+, +prefix:+, +tools:+, +requires_approval:+, ...), plus a
        #   transport: +command:+ (+args:+, +env:+, +cwd:+), +url:+
        #   (+headers:+, +bearer:+, +connection:+) or +transport:+; and +name:+
        def initialize(**options)
          @config = self.class.config.merge(transport_option(options)).merge(options)
          @config[:requires_approval] = approval_policy(@config[:requires_approval])
          raise ArgumentError, 'an MCP server needs command:, url: or transport:' unless @config[:transport]

          @name = (@config[:name] || default_name).to_s
          @clock = @config.delete(:clock) || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
          @lock = Monitor.new
          @session = nil
          @definitions = nil
          @infos = nil
          @stale = false
          @down_until = nil
          @last_error = nil
        end

        # Connects now (or again, when the connection died) and lists the
        # tools. Unlike {#tools}, it raises.
        #
        # @return [self]
        # @raise [ConnectionError, ProtocolError, RpcError, MissingToolError]
        def connect!
          @lock.synchronize do
            @down_until = nil
            drop_session unless @session&.alive?
            ensure_session
          end
          self
        end

        # The tools to offer, connecting first when needed. Empty while the
        # server is in an outage.
        #
        # @return [Array<Cosmos::Llm::Tool::Definition>]
        # @raise [MissingToolError]
        def tools
          @lock.synchronize do
            return [] if down?

            ensure_session
            relist if @stale
            @definitions
          end
        rescue *OUTAGES => e
          outage!(e)
          []
        end

        # Every tool the server lists, before +only+/+except+, as data.
        #
        # @return [Array<ToolInfo>]
        def tool_infos
          @lock.synchronize do
            ensure_session
            @infos
          end
        end

        # Calls a tool directly, by its offered or its server name.
        #
        # @param tool [Symbol, String]
        # @param arguments [Hash]
        # @yield [Progress] progress notifications, when the server sends them
        # @return [Cosmos::Llm::Tool::Outcome]
        # @raise [ArgumentError] for a tool this server does not offer
        def call(tool, arguments = {}, &)
          entry = @lock.synchronize do
            ensure_session
            @entries[tool.to_s] || @entries.values.find { |e| e[:info].name == tool.to_s }
          end
          raise ArgumentError, "MCP server #{name} offers no tool #{tool}" unless entry

          run(entry[:info], entry[:fixed], arguments, &)
        end

        # @return [Symbol] +:connected+, +:down+ (in an outage) or +:idle+
        def status
          @lock.synchronize do
            next :down if down?

            @session&.alive? ? :connected : :idle
          end
        end

        # @return [Float, nil] seconds until an outage ends
        def retry_in
          @lock.synchronize { down? ? @down_until - now : nil }
        end

        # @return [Exception, nil] what caused the last outage
        attr_reader :last_error

        # The server's resources (+resources/list+, every page).
        #
        # @return [Array<Resource>]
        def resources = list('resources/list', 'resources').filter_map { |r| Resource.from_mcp(r) }

        # @return [Array<ResourceTemplate>]
        def resource_templates
          list('resources/templates/list', 'resourceTemplates').filter_map { |r| ResourceTemplate.from_mcp(r) }
        end

        # @param uri [String]
        # @return [Array<ResourceContents>]
        def read_resource(uri)
          result = session_request('resources/read', 'uri' => uri.to_s)
          Array(result['contents']).filter_map { |c| ResourceContents.from_mcp(c) }
        end

        # @return [Array<PromptInfo>]
        def prompts = list('prompts/list', 'prompts').filter_map { |p| PromptInfo.from_mcp(p) }

        # @param prompt [String, Symbol]
        # @param arguments [Hash] string values, as MCP requires
        # @return [PromptResult]
        def get_prompt(prompt, arguments = {})
          args = arguments.to_h { |k, v| [k.to_s, v.to_s] }
          PromptResult.from_mcp(session_request('prompts/get', 'name' => prompt.to_s, 'arguments' => args))
        end

        # @return [Session, nil] the live session, if connected
        def session = @lock.synchronize { @session }

        # Disconnects. The next use connects again.
        #
        # @return [void]
        def close
          closed = @lock.synchronize do
            had = !@session.nil?
            drop_session
            had
          end
          emit(:closed) if closed
        end

        # @return [String]
        def inspect = "#<#{self.class.name || 'Cosmos::Llm::MCP::Server'} #{name} #{status}>"

        private

        def now = @clock.call

        def down? = !@down_until.nil? && now < @down_until

        def transport_option(options)
          if options.key?(:command)
            { transport: { type: :stdio, command: options.delete(:command), args: options.delete(:args) || [],
                           env: options.delete(:env) || {}, cwd: options.delete(:cwd) } }
          elsif options.key?(:url)
            { transport: { type: :http, url: options.delete(:url), headers: options.delete(:headers) || {},
                           bearer: options.delete(:bearer), connection: options.delete(:connection) } }
          else
            {}
          end
        end

        def approval_policy(policy)
          return policy if policy.respond_to?(:call)
          return :always if [true, :always].include?(policy)
          return :never if [false, :never].include?(policy)
          return policy.to_sym if APPROVALS.include?(policy.to_s.to_sym)

          raise ArgumentError, "requires_approval must be :destructive, true, false or a block, got #{policy.inspect}"
        end

        def default_name
          spec = @config[:transport]
          if self.class.name && self.class != Server
            self.class.name.split('::').last.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
          elsif spec.is_a?(Hash) && spec[:type] == :stdio
            File.basename(Array(spec[:command]).first.to_s)
          elsif spec.is_a?(Hash)
            URI(spec[:url].to_s).host.to_s
          else
            'mcp'
          end
        end

        # The live session; opens one when there is none. A session that
        # died is an outage, so the next connection waits for the backoff.
        def ensure_session
          if @session
            return @session if @session.alive?

            error = ConnectionError.new("MCP server #{name} went away: #{gone_reason}")
            drop_session
            raise error
          end
          open_session
        end

        def gone_reason
          transport = @session.transport
          tail = transport.respond_to?(:stderr_tail) ? transport.stderr_tail.strip : ''
          tail.empty? ? 'the connection closed' : tail.lines.last.strip
        end

        def open_session
          started = now
          session = Session.new(build_transport, timeout: @config[:timeout], client_info: @config[:client_info],
                                                 on_notification: method(:notification))
          session.open
          @session = session
          @down_until = nil
          relist
          emit(:connected, tools: @definitions.size, duration_ms: ((now - started) * 1000).round)
          session
        rescue StandardError
          drop_session
          raise
        end

        def build_transport
          spec = @config[:transport]
          return spec.call if spec.respond_to?(:call)
          return spec unless spec.is_a?(Hash)

          case spec[:type]
          when :stdio then Transport::Stdio.new(**spec.slice(:command, :args, :env, :cwd))
          when :http
            Transport::Http.new(**spec.slice(:url, :headers, :bearer, :connection),
                                egress_policy: @config[:egress_policy])
          else raise ArgumentError, "unknown MCP transport #{spec[:type].inspect}"
          end
        end

        def relist
          @stale = false
          @infos = @session.list('tools/list', 'tools').filter_map { |t| ToolInfo.from_mcp(name, t) }.freeze
          check_declared!
          @entries = selected_infos.to_h do |info|
            override = @config[:tools].fetch(info.name, {})
            entry = { info: info, fixed: stringify(override[:fixed_arguments] || {}) }
            [offered_name(info, override), entry.merge(definition: definition(info, override, entry[:fixed]))]
          end
          @definitions = @entries.values.map { |e| e[:definition] }.freeze
        end

        def check_declared!
          declared = (@config[:only] + @config[:except] + @config[:tools].keys).uniq
          available = @infos.map(&:name)
          missing = declared - available
          raise MissingToolError.new(name, missing, available) unless missing.empty?
        end

        def selected_infos
          only = @config[:only]
          @infos.select { |info| (only.empty? || only.include?(info.name)) && !@config[:except].include?(info.name) }
        end

        def offered_name(info, override)
          raw = override[:as] || "#{@config[:prefix]}#{info.name}"
          raw.gsub(NAME_PATTERN, '_')[0, 64]
        end

        def definition(info, override, fixed)
          server = self
          approval = approval_for(info, override)
          schema = without_fixed(info.input_schema, fixed.keys)
          text = override[:description] || (info.description.empty? ? info.title.to_s : info.description)
          Tool::Definition.new(offered_name(info, override)) do
            description text
            parameters schema
            effect info.effect unless info.effect == :unknown
            idempotent info.idempotent?
            billable info.billable
            requires_approval approval
            hints { { destructive: info.destructive? } }
            execute { |input| server.send(:run, info, fixed, input) }
          end
        end

        def approval_for(info, override)
          return override[:requires_approval] ? true : false if override.key?(:requires_approval)

          policy = @config[:requires_approval]
          return policy.call(info) ? true : false if policy.respond_to?(:call)

          policy == :always || (policy == :destructive && info.destructive?)
        end

        def without_fixed(schema, keys)
          return schema if keys.empty?

          copy = JSON.parse(JSON.generate(schema))
          copy['properties']&.reject! { |key, _| keys.include?(key) }
          copy['required'] = copy['required'] - keys if copy['required'].is_a?(Array)
          copy
        end

        def stringify(hash) = JSON.parse(JSON.generate(hash.to_h))

        # Runs one call. Never raises for the server's failures.
        def run(info, fixed, input, &on_progress)
          session = live_session
          return unavailable unless session

          on_progress ||= progress_sink(info)
          result = session.call_tool(info.name, stringify(input).merge(fixed), timeout: @config[:timeout],
                                     &on_progress)
          CallResult.to_outcome(result, source: "mcp:#{name}/#{info.name}", untrusted: !@config[:trusted])
        rescue TimeoutError => e
          Tool::Outcome.error("#{info.name} on MCP server #{name} timed out: #{e.message}")
        rescue ConnectionError => e
          outage!(e)
          unavailable
        rescue RpcError, ProtocolError => e
          Tool::Outcome.error("#{info.name} on MCP server #{name} failed: #{e.message}")
        end

        def live_session
          @lock.synchronize { down? ? nil : ensure_session }
        rescue *OUTAGES => e
          outage!(e)
          nil
        end

        def unavailable
          wait = retry_in
          after = wait ? " (retrying in #{wait.ceil}s)" : ''
          Tool::Outcome.error("MCP server #{name} is unavailable#{after}: #{@last_error&.message}")
        end

        def progress_sink(info)
          sink = @config[:on_progress]
          sink && ->(progress) { sink.call(info.name, progress) }
        end

        def list(method, key)
          @lock.synchronize { ensure_session }.list(method, key)
        end

        def session_request(method, params)
          @lock.synchronize { ensure_session }.request(method, params)
        end

        def notification(method, params)
          case method
          when 'notifications/tools/list_changed' then @stale = true
          when 'notifications/message' then @config[:on_log]&.call(params)
          end
        end

        def outage!(error)
          wait = (error.respond_to?(:retry_after) && error.retry_after) || @config[:backoff].to_f
          @lock.synchronize do
            drop_session
            @last_error = error
            @down_until = now + wait
          end
          emit(:outage, error: error.class.name, retry_in_ms: (wait * 1000).round)
        end

        def drop_session
          session = @session
          @session = nil
          @definitions = nil
          @entries = nil
          session&.close
        rescue StandardError
          nil
        end

        def emit(status, **fields)
          kind = transport_kind
          Cosmos::Llm::Instrumentation.emit('mcp_server') do
            Cosmos::Llm::Instrumentation::McpServerEvent.new(server: name, transport: kind, status: status, **fields)
          end
        end

        def transport_kind
          spec = @config[:transport]
          spec.is_a?(Hash) ? spec[:type] : :custom
        end
      end
    end
  end
end
