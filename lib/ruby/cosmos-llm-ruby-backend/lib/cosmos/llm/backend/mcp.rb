# frozen_string_literal: true

require 'json'
require_relative 'mcp_relay'

module Cosmos
  module Llm
    module Backend
      # Giving a foreign agent tools: per-run MCP bundles, per-backend
      # injection, and a tool server for our own tools (lib/TODO/-1132). The
      # Ruby half of the Rust crate's +mcp+ module.
      #
      # == The bundle and its lowering
      #
      # A {ToolBundle} lists the MCP servers one run gets. It rides on the
      # {Turn} (+tools:+), and {Planner.plan} lowers it with {.lower}, a pure
      # function with one case per {BackendSpec#mcp_injection}:
      #
      #   claude_mcp_json        .mcp.json in the working directory (see below)
      #   acp_merge              mcpServers on ACP session/new and session/load
      #   opencode_env_content   OPENCODE_CONFIG_CONTENT ({"mcp": {...}})
      #   codex_config_args      -c mcp_servers.<name>.… overrides, through the
      #                          spec's {mcp_arg} rule (stdio servers only)
      #
      # A turn with a bundle is refused for a backend with no injection.
      #
      # == Claude Code
      #
      # {.lower} gives Claude a +.mcp.json+ file, as in Rust, and the golden
      # file pins that. By default the Ruby planner does not write it into the
      # working directory, though: it writes the same contents to a private
      # temporary file and passes +--mcp-config <file> --strict-mcp-config+
      # ({Planner::CLAUDE_MCP_MODES}). A project's +.mcp.json+ needs approving
      # before +claude -p+ uses it, concurrent runs in one directory would
      # overwrite each other's, and a crash would leave it behind; a file per
      # run has none of those problems. +--strict-mcp-config+ also means the
      # run sees only the bundle's servers, not the user's own.
      # +claude_mcp: :mcp_json+ keeps the Rust behavior: merge into the
      # directory's +.mcp.json+ and put it back after the run ({.write_files}).
      #
      # == Our tools over MCP
      #
      # {ToolServer} (+require 'cosmos/llm/backend/tool_server'+, which needs
      # the +cosmos-llm-tool+ gem) serves +Cosmos::Llm::Tool::Definition+s as
      # an MCP server. Each +tools/call+ goes through our approver, exactly as
      # a native call would. The agent starts MCP servers as subprocesses, but
      # the tools and the approver live in the host, so {ToolServer#listen}
      # binds a loopback socket with a per-run bearer token, and the agent is
      # given a stdio relay (+exe/cosmos-llm-mcp-relay+) that connects back and
      # presents the token first. Register the token with the trace redactor
      # ({ServerHandle#redactor}).
      module Mcp
        # The file Claude Code reads project MCP servers from.
        CLAUDE_MCP_FILE = '.mcp.json'

        # The variable OpenCode reads inline config from.
        OPENCODE_CONFIG_ENV = 'OPENCODE_CONFIG_CONTENT'

        # Why a bundle cannot be handed to a backend. +kind+ is one of
        # +:unsupported+, +:bad_name+, +:duplicate_name+, +:incomplete+,
        # +:local_tools_unserved+, +:two_hosts+, +:transport+; +server+ names
        # the server when there is one.
        class McpError < StandardError
          attr_reader :kind, :server

          MESSAGES = {
            unsupported: ->(_) { 'this backend takes no MCP servers' },
            bad_name: ->(s) { "MCP server name #{s.inspect} has no usable characters" },
            duplicate_name: ->(s) { "two different MCP servers are named #{s.inspect}" },
            incomplete: ->(s) { "MCP server #{s.inspect} has no command or URL" },
            local_tools_unserved: ->(_) { 'the bundle has local tools but no host server' },
            two_hosts: ->(_) { 'the bundle has more than one host server' },
            transport: ->(s) { "MCP server #{s.inspect}: this backend cannot use http servers" }
          }.freeze

          def initialize(kind, server = nil)
            @kind = kind
            @server = server
            super(MESSAGES.fetch(kind).call(server))
          end
        end

        # How to reach one MCP server: +:stdio+ (+command+, +args+, +env+) or
        # +:http+ (+url+, +headers+). Mirrors the Rust +McpTransport+ (tagged
        # by +type+).
        McpTransport = Data.define(:type, :command, :args, :env, :url, :headers) do
          def initialize(type:, command: nil, args: [], env: {}, url: nil, headers: {})
            type = Wire.enum(type, %i[stdio http], 'mcp transport')
            super(type: type, command: command&.to_s, args: Array(args).map(&:to_s).freeze,
                  env: env.to_h { |k, v| [k.to_s, v.to_s] }.sort.to_h.freeze, url: url&.to_s,
                  headers: headers.to_h { |k, v| [k.to_s, v.to_s] }.sort.to_h.freeze)
          end

          # @return [McpTransport]
          def self.from_h(hash)
            h = Wire.hash(hash, 'mcp transport')
            new(type: h.fetch('type'), command: h['command'], args: h['args'] || [], env: h['env'] || {},
                url: h['url'], headers: h['headers'] || {})
          end

          def stdio? = type == :stdio

          # @return [Hash]
          def to_h
            if stdio?
              hash = { 'type' => 'stdio', 'command' => command }
              hash['args'] = args unless args.empty?
              hash['env'] = env unless env.empty?
            else
              hash = { 'type' => 'http', 'url' => url }
              hash['headers'] = headers unless headers.empty?
            end
            hash
          end

          # @raise [McpError] +:incomplete+ with no command or URL
          def check(name)
            target = stdio? ? command : url
            raise McpError.new(:incomplete, name) if target.to_s.strip.empty?
          end
        end

        # One MCP server a run gets. +host+ marks the one that serves the
        # bundle's {ToolBundle#local_tools} (our {ToolServer}, through its
        # relay). Mirrors the Rust +McpServerSpec+.
        McpServerSpec = Data.define(:name, :transport, :host) do
          def initialize(name:, transport:, host: false)
            transport = McpTransport.from_h(transport) unless transport.is_a?(McpTransport)
            super(name: name.to_s, transport: transport, host: host ? true : false)
          end

          # A stdio server.
          #
          # @return [McpServerSpec]
          def self.stdio(name, command, args: [], env: {}, host: false)
            new(name: name, transport: McpTransport.new(type: :stdio, command: command, args: args, env: env),
                host: host)
          end

          # An HTTP server.
          #
          # @return [McpServerSpec]
          def self.http(name, url, headers: {})
            new(name: name, transport: McpTransport.new(type: :http, url: url, headers: headers))
          end

          # @return [McpServerSpec]
          def self.from_h(hash)
            h = Wire.hash(hash, 'mcp server')
            new(name: h.fetch('name'), transport: h.fetch('transport'), host: h['host'])
          end

          # @return [Hash]
          def to_h
            hash = { 'name' => name, 'transport' => transport.to_h }
            hash['host'] = true if host
            hash
          end
        end

        # The MCP servers one run gets, and the specs of the local tools the
        # host server offers (+ToolSpec+ hashes in the Rust serde shape, kept
        # as they are). Mirrors the Rust +ToolBundle+
        # (+tests/golden/tool_bundle.json+).
        ToolBundle = Data.define(:mcp_servers, :local_tools) do
          def initialize(mcp_servers: [], local_tools: [])
            servers = mcp_servers.map { |s| s.is_a?(McpServerSpec) ? s : McpServerSpec.from_h(s) }
            super(mcp_servers: servers.freeze, local_tools: JSON.parse(JSON.generate(local_tools)).freeze)
          end

          # @return [ToolBundle]
          def self.from_h(hash)
            h = Wire.hash(hash, 'tool bundle')
            new(mcp_servers: h['mcp_servers'] || [], local_tools: h['local_tools'] || [])
          end

          def empty? = mcp_servers.empty? && local_tools.empty?

          # @return [ToolBundle] with +server+ added
          def server(server) = with(mcp_servers: mcp_servers + [server])

          # The bundle as a backend gets it: names sanitized (anything but
          # ASCII letters, digits, +_+ and +-+ becomes +_+), identical
          # duplicates merged, and the rules checked.
          #
          # @return [ToolBundle]
          # @raise [McpError]
          def checked
            servers = []
            mcp_servers.each do |s|
              s = s.with(name: Mcp.sanitize_name(s.name))
              s.transport.check(s.name)
              other = servers.find { |o| o.name == s.name }
              raise McpError.new(:duplicate_name, s.name) if other && other != s

              servers << s unless other
            end
            hosts = servers.count(&:host)
            raise McpError, :two_hosts if hosts > 1
            raise McpError, :local_tools_unserved if hosts.zero? && !local_tools.empty?

            with(mcp_servers: servers)
          end

          # @return [Hash]
          def to_h
            hash = {}
            hash['mcp_servers'] = mcp_servers.map(&:to_h) unless mcp_servers.empty?
            hash['local_tools'] = local_tools unless local_tools.empty?
            hash
          end
        end

        # A file to write into the working directory before spawning, and put
        # back afterwards. +contents+ is JSON.
        InjectedFile = Data.define(:path, :contents) do
          def initialize(path:, contents:)
            super(path: path.to_s, contents: JSON.parse(JSON.generate(contents)).freeze)
          end

          # @return [InjectedFile]
          def self.from_h(hash)
            h = Wire.hash(hash, 'injected file')
            new(path: h.fetch('path'), contents: h.fetch('contents'))
          end

          # @return [Hash]
          def to_h = { 'path' => path, 'contents' => contents }
        end

        # What one backend reads a bundle from. Mirrors the Rust
        # +McpLowering+ (+tests/golden/mcp_lowering_claude.json+).
        McpLowering = Data.define(:files, :env, :args, :protocol_fields) do
          def initialize(files: [], env: {}, args: [], protocol_fields: {})
            super(files: files.map { |f| f.is_a?(InjectedFile) ? f : InjectedFile.from_h(f) }.freeze,
                  env: env.to_h { |k, v| [k.to_s, v.to_s] }.sort.to_h.freeze, args: args.map(&:to_s).freeze,
                  protocol_fields: JSON.parse(JSON.generate(protocol_fields)).sort.to_h.freeze)
          end

          # @return [McpLowering]
          def self.from_h(hash)
            h = Wire.hash(hash, 'mcp lowering')
            new(files: h['files'] || [], env: h['env'] || {}, args: h['args'] || [],
                protocol_fields: h['protocol_fields'] || {})
          end

          def empty? = files.empty? && env.empty? && args.empty? && protocol_fields.empty?

          # @return [Hash]
          def to_h
            hash = {}
            hash['files'] = files.map(&:to_h) unless files.empty?
            hash['env'] = env unless env.empty?
            hash['args'] = args unless args.empty?
            hash['protocol_fields'] = protocol_fields unless protocol_fields.empty?
            hash
          end
        end

        # Why {.write_files} refused: +:io+, +:not_an_object+ (the file there
        # is not a JSON object) or +:outside+ (not a plain relative path).
        class InjectError < StandardError
          attr_reader :kind, :path

          def initialize(kind, path, detail = nil)
            @kind = kind
            @path = path
            super(case kind
                  when :not_an_object then "#{path} exists and is not a JSON object; not overwriting it"
                  when :outside then "#{path} is not a plain relative path"
                  else "could not write #{path}: #{detail}"
                  end)
          end
        end

        # The files {.write_files} wrote, and what was there before.
        # {#restore} puts each back (or removes it), once.
        class WrittenFiles
          def initialize
            @written = []
            @lock = Mutex.new
          end

          # @api private
          def add(path, original) = @written << [path, original]

          def empty? = @written.empty?

          # @return [Array<String>]
          def paths = @written.map(&:first)

          # Puts every file back as it was, newest first.
          def restore
            @lock.synchronize do
              while (path, original = @written.pop)
                begin
                  original ? File.binwrite(path, original) : File.delete(path)
                rescue SystemCallError
                  nil
                end
              end
            end
          end
        end

        module_function

        # Lowers a bundle into what one backend reads. Pure.
        #
        # @param bundle [ToolBundle]
        # @param injection [Symbol] a {BackendSpec#mcp_injection}
        # @return [McpLowering]
        # @raise [McpError]
        # @example
        #   b = Cosmos::Llm::Backend::Mcp::ToolBundle.new(
        #     mcp_servers: [Cosmos::Llm::Backend::Mcp::McpServerSpec.stdio('crm', '/bin/crm')]
        #   )
        #   Cosmos::Llm::Backend::Mcp.lower(b, :codex_config_args).args.first(2)
        #   # => ["-c", "mcp_servers.crm.command=\"/bin/crm\""]
        def lower(bundle, injection)
          return McpLowering.new if bundle.empty?

          servers = bundle.checked.mcp_servers
          case injection.to_sym
          when :claude_mcp_json
            map = servers.to_h { |s| [s.name, claude_entry(s)] }
            McpLowering.new(files: [InjectedFile.new(path: CLAUDE_MCP_FILE, contents: { 'mcpServers' => map })])
          when :acp_merge then McpLowering.new(protocol_fields: { 'mcpServers' => servers.map { |s| acp_entry(s) } })
          when :opencode_env_content
            map = servers.to_h { |s| [s.name, opencode_entry(s)] }
            McpLowering.new(env: { OPENCODE_CONFIG_ENV => JSON.generate('mcp' => map) })
          when :codex_config_args then McpLowering.new(args: servers.flat_map { |s| codex_args(s) })
          else raise McpError, :unsupported
          end
        end

        # @api private
        def sanitize_name(name)
          clean = name.strip.gsub(/[^A-Za-z0-9_-]/, '_')
          raise McpError.new(:bad_name, name) if clean.delete('_').empty?

          clean
        end

        # @api private
        def claude_entry(s)
          t = s.transport
          if t.stdio?
            { 'type' => 'stdio', 'command' => t.command, 'args' => t.args, 'env' => t.env }
          else
            { 'type' => 'http', 'url' => t.url, 'headers' => t.headers }
          end
        end

        # @api private
        def pairs(map) = map.map { |k, v| { 'name' => k, 'value' => v } }

        # @api private
        def acp_entry(s)
          t = s.transport
          if t.stdio?
            { 'name' => s.name, 'command' => t.command, 'args' => t.args, 'env' => pairs(t.env) }
          else
            { 'type' => 'http', 'name' => s.name, 'url' => t.url, 'headers' => pairs(t.headers) }
          end
        end

        # @api private
        def opencode_entry(s)
          t = s.transport
          if t.stdio?
            { 'type' => 'local', 'command' => [t.command, *t.args], 'environment' => t.env, 'enabled' => true }
          else
            { 'type' => 'remote', 'url' => t.url, 'headers' => t.headers, 'enabled' => true }
          end
        end

        # @api private
        def codex_args(s)
          t = s.transport
          raise McpError.new(:transport, s.name) unless t.stdio?

          key = "mcp_servers.#{s.name}"
          out = ['-c', "#{key}.command=#{JSON.generate(t.command)}", '-c', "#{key}.args=#{JSON.generate(t.args)}"]
          unless t.env.empty?
            table = t.env.map { |k, v| "#{JSON.generate(k)} = #{JSON.generate(v)}" }.join(', ')
            out.push('-c', "#{key}.env={#{table}}")
          end
          out
        end

        # Writes each file into +cwd+, merging into a JSON object already
        # there (one level deep: our servers are added to its
        # +mcpServers+), and returns what to {WrittenFiles#restore}. Nothing
        # is overwritten that is not a JSON object.
        #
        # @param cwd [String]
        # @param files [Array<InjectedFile>]
        # @return [WrittenFiles]
        # @raise [InjectError] (the files written so far are put back)
        def write_files(cwd, files)
          done = WrittenFiles.new
          files.each do |f|
            parts = f.path.split(%r{[/\\]})
            if f.path.start_with?('/') || parts.empty? || parts.intersect?(['', '.', '..'])
              raise InjectError.new(:outside, f.path)
            end

            path = File.join(cwd, f.path)
            original = read_original(path)
            merged = original ? merge(parse_object(original, path), f.contents) : f.contents
            begin
              File.write(path, "#{JSON.pretty_generate(merged)}\n")
            rescue SystemCallError => e
              raise InjectError.new(:io, path, e.message)
            end
            done.add(path, original)
          end
          done
        rescue InjectError
          done.restore
          raise
        end

        # @api private
        def read_original(path)
          File.binread(path)
        rescue Errno::ENOENT
          nil
        rescue SystemCallError => e
          raise InjectError.new(:io, path, e.message)
        end

        # @api private
        def parse_object(bytes, path)
          v = JSON.parse(bytes)
          raise InjectError.new(:not_an_object, path) unless v.is_a?(Hash)

          v
        rescue JSON::ParserError
          raise InjectError.new(:not_an_object, path)
        end

        # @api private
        def merge(base, ours)
          out = base.dup
          ours.each do |k, v|
            out[k] = out[k].is_a?(Hash) && v.is_a?(Hash) ? out[k].merge(v) : v
          end
          out
        end
      end
    end
  end
end
