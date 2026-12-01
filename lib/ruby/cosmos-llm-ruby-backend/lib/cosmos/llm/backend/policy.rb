# frozen_string_literal: true

require 'digest'
require 'json'

module Cosmos
  module Llm
    module Backend
      # The portable kinds of tool, in a fixed order (the Rust +GrantKind+
      # and the variant order of +ToolGrant+, which sorting follows).
      GRANT_KINDS = %i[web_search web_fetch read edit shell].freeze

      # How a {ToolPolicySpec} renders, as in the Rust +PolicyLowering+.
      POLICY_LOWERINGS = %i[claude_flags args opencode_config gemini_policy_file].freeze

      # Which shell patterns a CLI can express, as in the Rust
      # +ShellPatterns+: +:none+ (a patterned shell grant is refused),
      # +:prefix+ (only +<prefix> *+) or +:glob+ (any glob).
      SHELL_PATTERN_MODES = %i[none prefix glob].freeze

      # One thing a {ToolPolicy} allows: a {GRANT_KINDS} name, and for
      # +:shell+ an optional +pattern+, a glob over the command line where
      # +*+ matches anything (+djb-exa *+). A shell grant without a pattern
      # allows any command. Mirrors the Rust +ToolGrant+; {#to_h} is its
      # serde shape.
      #
      # @example
      #   Cosmos::Llm::Backend::ToolGrant.from_h('tool' => 'shell', 'pattern' => 'djb-exa *')
      #   # => #<data ToolGrant tool=:shell, pattern="djb-exa *">
      ToolGrant = Data.define(:tool, :pattern) do
        def initialize(tool:, pattern: nil)
          tool = Wire.enum(tool, GRANT_KINDS, 'tool grant')
          raise ArgumentError, "a #{tool} grant takes no pattern" if pattern && tool != :shell

          super(tool: tool, pattern: pattern&.to_s&.freeze)
        end

        # @return [ToolGrant] shell commands matching +pattern+
        def self.shell(pattern) = new(tool: :shell, pattern: pattern)

        # @return [ToolGrant] any shell command
        def self.any_shell = new(tool: :shell)

        # @return [ToolGrant]
        def self.web_search = new(tool: :web_search)

        # @return [ToolGrant]
        def self.web_fetch = new(tool: :web_fetch)

        # @return [ToolGrant]
        def self.read = new(tool: :read)

        # @return [ToolGrant]
        def self.edit = new(tool: :edit)

        # @return [ToolGrant]
        def self.from_h(hash)
          h = Wire.hash(hash, 'tool grant')
          new(tool: h.fetch('tool'), pattern: h['pattern'])
        end

        # The grant's kind.
        #
        # @return [Symbol] one of {GRANT_KINDS}
        def kind = tool

        # The order Rust derives: by kind, then a shell without a pattern
        # before one with, then by pattern.
        #
        # @return [Array]
        def sort_key = [GRANT_KINDS.index(tool), pattern ? 1 : 0, pattern.to_s]

        # @return [Hash] the serde shape
        def to_h = pattern ? { 'tool' => tool.to_s, 'pattern' => pattern } : { 'tool' => tool.to_s }
      end

      # What a turn's agent may use: the grants, and nothing else
      # (lib/TODO/-1031). Portable data; a spec's {ToolPolicySpec} says how
      # its CLI expresses one and {Policy.lower} renders it. Mirrors the Rust
      # +ToolPolicy+ (+tests/golden/tool_policy.json+).
      #
      # +deny_rest+ must be true: it is spelled out so that a policy file
      # says what it means.
      #
      # @example
      #   p = Cosmos::Llm::Backend::ToolPolicy.new
      #                                       .grant(Cosmos::Llm::Backend::ToolGrant.web_search)
      #                                       .grant(Cosmos::Llm::Backend::ToolGrant.shell('djb-exa *'))
      #   p.allows?(:web_search) # => true
      #   p.allows?(:edit)       # => false
      #   p.shell_patterns       # => ["djb-exa *"]
      ToolPolicy = Data.define(:allow, :deny_rest) do
        def initialize(allow: [], deny_rest: true)
          raise ArgumentError, 'deny_rest must be true or false' unless [true, false].include?(deny_rest)

          super(allow: allow.map { |g| g.is_a?(ToolGrant) ? g : ToolGrant.from_h(g) }.freeze, deny_rest: deny_rest)
        end

        # @return [ToolPolicy]
        def self.from_h(hash)
          h = Wire.hash(hash, 'tool policy')
          new(allow: h['allow'] || [], deny_rest: h.fetch('deny_rest', true))
        end

        # @param grant [ToolGrant]
        # @return [ToolPolicy] with +grant+ added
        def grant(grant) = with(allow: allow + [grant])

        # Whether any grant has this kind.
        def allows?(kind) = allow.any? { |g| g.kind == kind.to_sym }

        # The kinds granted, in {GRANT_KINDS} order.
        #
        # @return [Array<Symbol>]
        def kinds = GRANT_KINDS.select { |k| allows?(k) }

        # The shell patterns granted, sorted and without repeats: nil when
        # shell is not granted or any command is.
        #
        # @return [Array<String>, nil]
        def shell_patterns
          shells = allow.select { |g| g.kind == :shell }
          return nil if shells.empty? || shells.any? { |g| g.pattern.nil? }

          shells.map(&:pattern).uniq.sort
        end

        # Whether shell is granted for every command.
        def any_shell? = allow.any? { |g| g.kind == :shell && g.pattern.nil? }

        # The same policy with grants sorted and repeats removed, and a
        # patterned shell grant dropped when any command is granted.
        #
        # @return [ToolPolicy]
        def normalized
          wide = any_shell?
          kept = allow.reject { |g| wide && g.kind == :shell && g.pattern }
          with(allow: kept.uniq.sort_by(&:sort_key))
        end

        # A stable digest of the normalized policy, +sha256:<hex>+, the same
        # as the Rust one: two policies that allow the same things have the
        # same digest, which keys canary results ({Verify}).
        #
        # @return [String]
        def digest = "sha256:#{Digest::SHA256.hexdigest(JSON.generate(normalized.to_h))}"

        # What is wrong with the policy anywhere, or nil.
        #
        # @return [String, nil]
        def problem
          return 'deny_rest must be true: only allowlists are supported' unless deny_rest

          allow.each do |g|
            next unless g.kind == :shell && g.pattern

            return 'an empty shell pattern' if g.pattern.strip.empty?
            return "shell pattern #{g.pattern.inspect} has a control character" if g.pattern.match?(/[\n\r\0]/)
          end
          nil
        end

        # @return [Hash] the serde shape
        def to_h = { 'allow' => allow.map(&:to_h), 'deny_rest' => deny_rest }
      end

      # How a CLI's spec expresses a {ToolPolicy}: the +tool_policy+ block of
      # a {BackendSpec}. Mirrors the Rust +ToolPolicySpec+.
      #
      # - +lowering+: one of {POLICY_LOWERINGS};
      # - +grants+: for each {GRANT_KINDS} name the CLI can express, its
      #   native tool names, or its arguments for +:args+. A kind missing
      #   here is refused;
      # - +shell_patterns+: one of {SHELL_PATTERN_MODES};
      # - +always+: kinds the CLI keeps even when restricted (Codex always
      #   runs read-only shell commands). A policy must grant them;
      # - +args+: added whenever a policy is applied;
      # - +native_tools+: for +:opencode_config+, every built-in tool, so
      #   that those not granted are switched off by name.
      ToolPolicySpec = Data.define(:lowering, :grants, :shell_patterns, :always, :args, :native_tools) do
        def initialize(lowering:, grants: {}, shell_patterns: :none, always: [], args: [], native_tools: [])
          super(lowering: Wire.enum(lowering, POLICY_LOWERINGS, 'policy lowering'),
                grants: grants.to_h { |k, v| [k.to_s, Wire.strings(v, "tool_policy.grants.#{k}")] }.sort.to_h.freeze,
                shell_patterns: Wire.enum(shell_patterns, SHELL_PATTERN_MODES, 'shell patterns'),
                always: always.map { |k| Wire.enum(k, GRANT_KINDS, 'grant kind') }.freeze,
                args: Wire.strings(args, 'tool_policy.args'),
                native_tools: Wire.strings(native_tools, 'tool_policy.native_tools'))
        end

        # @return [ToolPolicySpec, nil]
        def self.from_h(hash)
          return nil if hash.nil?

          h = Wire.hash(hash, 'tool_policy')
          new(lowering: h.fetch('lowering'), grants: Wire.hash(h['grants'] || {}, 'tool_policy.grants'),
              shell_patterns: h['shell_patterns'] || :none, always: h['always'] || [], args: h['args'] || [],
              native_tools: h['native_tools'] || [])
        end

        # The native names (or arguments) of a kind.
        #
        # @return [Array<String>]
        def natives(kind) = grants.fetch(kind.to_s, [])

        # Mistakes in the block, in the words of the Rust +problems+; used by
        # {BackendSpec#validate}.
        #
        # @return [Array<String>]
        def problems
          out = grants.keys.reject { |k| GRANT_KINDS.include?(k.to_sym) }
                      .map { |k| "tool_policy.grants: unknown kind #{k.inspect}" }
          always.each do |kind|
            out << "tool_policy: #{kind} is in both always and grants" if grants.key?(kind.to_s)
          end
          return out unless lowering == :opencode_config

          grants.each do |kind, names|
            names.each do |n|
              out << "tool_policy.grants.#{kind}: #{n.inspect} is not in native_tools" unless native_tools.include?(n)
            end
          end
          out << 'tool_policy: opencode_config needs native_tools' if native_tools.empty?
          out
        end

        # Whether the lowering puts anything on the command line, so that the
        # spec needs a rule using +{policy_arg}+.
        def uses_args? = lowering != :opencode_config || !args.empty?

        # @return [Hash] the serde shape
        def to_h
          hash = { 'lowering' => lowering.to_s, 'grants' => grants }
          hash['shell_patterns'] = shell_patterns.to_s unless shell_patterns == :none
          hash['always'] = always.map(&:to_s) unless always.empty?
          hash['args'] = args unless args.empty?
          hash['native_tools'] = native_tools unless native_tools.empty?
          hash
        end
      end

      # Why a policy cannot be lowered for a backend. Mirrors the Rust
      # +PolicyError+; +kind+ is one of:
      #
      # - +:unsupported+: the spec has no +tool_policy+ block;
      # - +:invalid+: the policy itself is malformed;
      # - +:grant+: a grant the CLI cannot express exactly (+grant+ is its
      #   JSON, +reason+ says why);
      # - +:always+: the CLI keeps a kind (+grant+) the policy does not grant.
      class PolicyError < StandardError
        # @return [Symbol]
        attr_reader :kind
        # @return [String, nil] the grant as JSON, or the kind always allowed
        attr_reader :grant
        # @return [String, nil]
        attr_reader :reason

        def initialize(kind, grant: nil, reason: nil)
          @kind = kind
          @grant = grant
          @reason = reason
          super(describe)
        end

        # @return [PolicyError]
        def self.unsupported = new(:unsupported)

        # @return [PolicyError]
        def self.invalid(reason) = new(:invalid, reason: reason)

        # @return [PolicyError]
        def self.for_grant(grant, reason) = new(:grant, grant: JSON.generate(grant.to_h), reason: reason)

        # @return [PolicyError]
        def self.always(kind) = new(:always, grant: kind.to_s)

        private

        def describe
          case kind
          when :unsupported then 'it cannot restrict its tools (no tool_policy in its spec)'
          when :invalid then "bad tool policy: #{reason}"
          when :grant then "it cannot grant #{grant} exactly: #{reason}"
          else "it always allows #{grant} when restricted; grant it explicitly to use this policy"
          end
        end
      end

      # What a policy becomes for one backend: the output of {Policy.lower}.
      # +args+ go through +{policy_arg}+, one per repeat; +env_json+ holds
      # JSON objects to merge into environment variables
      # (+OPENCODE_CONFIG_CONTENT+), ours winning on a clash; +files+ are
      # {PromptFile}s written before spawning and removed afterwards.
      # Mirrors the Rust +PolicyLowered+
      # (+tests/golden/policy_lowerings.json+).
      PolicyLowered = Data.define(:args, :env_json, :files) do
        def initialize(args: [], env_json: {}, files: [])
          super(args: args.map(&:to_s).freeze, env_json: env_json.to_h { |k, v| [k.to_s, v] }.sort.to_h.freeze,
                files: files.map { |f| f.is_a?(PromptFile) ? f : PromptFile.from_h(f) }.freeze)
        end

        # @return [PolicyLowered]
        def self.from_h(hash)
          h = Wire.hash(hash, 'policy lowering')
          new(args: h['args'] || [], env_json: h['env_json'] || {}, files: h['files'] || [])
        end

        # @return [Hash] the serde shape
        def to_h
          hash = {}
          hash['args'] = args unless args.empty?
          hash['env_json'] = env_json unless env_json.empty?
          hash['files'] = files.map(&:to_h) unless files.empty?
          hash
        end
      end

      # Tool policies (lib/TODO/-1031): "you may search the web and run
      # these two commands, nothing else", lowered into each CLI's own flags
      # or config. Mirrors the Rust +policy+ module.
      #
      # A grant the CLI cannot express exactly is an error at plan time; a
      # policy is never rounded up to a broader one. Every restriction is a
      # flag or a config key the CLI is trusted to honor, and a renamed key
      # fails open, so {Planner.plan} refuses a policy until a live canary
      # ({Verify}) has shown that it holds on the installed executable.
      #
      #   claude_flags        --tools (the built-ins offered), --allowedTools
      #                       (pre-approved, with Bash(pattern)), plus the
      #                       spec's args (--permission-mode dontAsk)
      #   args                each grant's arguments, plus the spec's args
      #                       (Codex: --search, --sandbox read-only)
      #   opencode_config     tools and permission in OPENCODE_CONFIG_CONTENT
      #   gemini_policy_file  a policy-engine TOML file passed with --policy
      module Policy
        # Rule priorities in the Gemini policy file. Both sit at the top of
        # the user tier (0-999), so a user's own rules rarely outrank them.
        GEMINI_DENY_PRIORITY = 998
        # @see GEMINI_DENY_PRIORITY
        GEMINI_ALLOW_PRIORITY = 999

        module_function

        # The kind of a tool by its canonical name (after the
        # {ToolNameMap}), for reading an event stream.
        #
        # @param name [String]
        # @return [Symbol, nil]
        def kind_of_canonical_tool(name)
          case name
          when 'bash' then :shell
          when 'edit', 'write', 'multi_edit' then :edit
          when 'read', 'grep', 'glob', 'ls' then :read
          when 'web_fetch' then :web_fetch
          when 'web_search' then :web_search
          end
        end

        # Lowers +policy+ for a backend whose spec says +spec+. Pure.
        #
        # +bundle+ is the turn's MCP servers: they were handed over on
        # purpose, so where the CLI would otherwise deny them (+claude_flags+,
        # +gemini_policy_file+) they are allowed by server name. +scratch+
        # names the policy file for lowerings that need one.
        #
        # @param policy [ToolPolicy]
        # @param spec [ToolPolicySpec]
        # @param bundle [Mcp::ToolBundle]
        # @param scratch [String]
        # @return [PolicyLowered]
        # @raise [PolicyError] for a grant the CLI cannot express exactly
        # @example
        #   spec = Cosmos::Llm::Backend::Registry.builtin['claude'].tool_policy
        #   policy = Cosmos::Llm::Backend::ToolPolicy.new.grant(Cosmos::Llm::Backend::ToolGrant.web_search)
        #   bundle = Cosmos::Llm::Backend::Mcp::ToolBundle.new
        #   Cosmos::Llm::Backend::Policy.lower(policy, spec, bundle, '/tmp/p.toml').args
        #   # => ["--tools", "WebSearch", "--allowedTools", "WebSearch", "--permission-mode", "dontAsk"]
        def lower(policy, spec, bundle, scratch)
          problem = policy.problem
          raise PolicyError.invalid(problem) if problem

          policy = policy.normalized
          check_expressible(policy, spec)
          lowered = case spec.lowering
                    when :args then PolicyLowered.new(args: policy.kinds.flat_map { |k| spec.natives(k) })
                    when :claude_flags then PolicyLowered.new(args: claude_flags(policy, spec, bundle))
                    when :opencode_config
                      PolicyLowered.new(env_json: { Mcp::OPENCODE_CONFIG_ENV => opencode_config(policy, spec) })
                    else
                      PolicyLowered.new(args: ['--policy', scratch.to_s],
                                        files: [PromptFile.new(path: scratch.to_s,
                                                               contents: gemini_policy(policy, spec, bundle))])
                    end
          lowered.with(args: lowered.args + spec.args)
        end

        # Every grant must be expressible before anything is rendered.
        # @api private
        def check_expressible(policy, spec)
          spec.always.each { |kind| raise PolicyError.always(kind) unless policy.allows?(kind) }
          policy.allow.each do |g|
            if spec.always.include?(g.kind)
              raise PolicyError.for_grant(g, 'its shell cannot be limited to patterns') if g.pattern

              next
            end
            unless spec.grants.key?(g.kind.to_s)
              raise PolicyError.for_grant(g, 'the CLI has no such tool, or cannot switch it on alone')
            end

            check_pattern(g, spec) if g.pattern
          end
        end

        # @api private
        def check_pattern(grant, spec)
          p = grant.pattern
          case spec.shell_patterns
          when :none then raise PolicyError.for_grant(grant, 'it cannot limit shell to patterns')
          when :prefix
            prefix = p.end_with?(' *') ? p.delete_suffix(' *') : nil
            return if prefix && !prefix.include?('*') && !prefix.strip.empty?

            raise PolicyError.for_grant(grant, 'it only matches command prefixes; write the pattern as `<prefix> *`')
          else
            return unless spec.lowering == :claude_flags && p.match?(/[,()]/)

            raise PolicyError.for_grant(grant, 'a pattern for --allowedTools cannot hold `,`, `(` or `)`')
          end
        end

        # @api private
        def claude_flags(policy, spec, bundle)
          offered = []
          allowed = []
          patterns = policy.shell_patterns
          policy.kinds.each do |kind|
            spec.natives(kind).each do |name|
              offered << name unless offered.include?(name)
              names = kind == :shell && patterns ? patterns.map { |p| "#{name}(#{p})" } : [name]
              names.each { |n| allowed << n unless allowed.include?(n) }
            end
          end
          bundle.mcp_servers.each do |server|
            n = "mcp__#{server.name}"
            allowed << n unless allowed.include?(n)
          end
          args = ['--tools', offered.join(',')]
          args += ['--allowedTools', allowed.join(',')] unless allowed.empty?
          args
        end

        # +{"tools": {...}, "permission": {...}}+ for +OPENCODE_CONFIG_CONTENT+.
        #
        # Every built-in tool is named: on when granted, off otherwise. The
        # +permission+ block covers the three tools OpenCode gates (+edit+,
        # +bash+, +webfetch+) with +allow+ or +deny+, never +ask+, so a
        # headless run cannot stop on a prompt.
        #
        # @api private
        def opencode_config(policy, spec)
          on = policy.kinds.flat_map { |k| spec.natives(k) }
          tools = spec.native_tools.to_h { |n| [n, on.include?(n)] }
          verdict = ->(kind) { policy.allows?(kind) ? 'allow' : 'deny' }
          patterns = policy.shell_patterns
          bash = patterns ? { '*' => 'deny' }.merge(patterns.to_h { |p| [p, 'allow'] }) : verdict.call(:shell)
          { 'tools' => tools,
            'permission' => { 'edit' => verdict.call(:edit), 'bash' => bash, 'webfetch' => verdict.call(:web_fetch) } }
        end

        # A JSON string literal is a valid TOML basic string.
        # @api private
        def toml_str(str) = JSON.generate(str.to_s)

        # @api private
        def toml_list(items) = "[#{items.map { |s| toml_str(s) }.join(', ')}]"

        # The Gemini CLI policy file: deny every tool, then allow the grants.
        # @api private
        def gemini_policy(policy, spec, bundle)
          out = +"# Written by cosmos-llm-backend for one turn.\n"
          rule = ->(lines) { out << "\n[[rule]]\n" << lines.map { |l| "#{l}\n" }.join }
          rule.call(['toolName = "*"', 'decision = "deny"', "priority = #{GEMINI_DENY_PRIORITY}"])
          allow = ['decision = "allow"', "priority = #{GEMINI_ALLOW_PRIORITY}"]
          plain = []
          patterns = policy.shell_patterns
          policy.kinds.each do |kind|
            names = spec.natives(kind)
            if kind == :shell && patterns
              prefixes = patterns.filter_map { |p| p.delete_suffix(' *') if p.end_with?(' *') }
              names.each do |n|
                rule.call(["toolName = #{toml_str(n)}", "commandPrefix = #{toml_list(prefixes)}", *allow])
              end
              next
            end
            plain.concat(names)
          end
          rule.call(["toolName = #{toml_list(plain)}", *allow]) unless plain.empty?
          bundle.mcp_servers.each do |server|
            rule.call(["mcpName = #{toml_str(server.name)}", 'toolName = "*"', *allow])
          end
          out
        end

        # Merges +extra+ into the JSON object held in +env[key]+ (or an empty
        # one): objects merge key by key, recursively, and +extra+ wins on any
        # other clash.
        #
        # @param env [Hash{String => String}]
        # @param key [String]
        # @param extra [Hash]
        # @return [Hash{String => String}] a new environment
        def merge_env_json(env, key, extra)
          base = begin
            env.key?(key) ? JSON.parse(env[key]) : {}
          rescue JSON::ParserError
            {}
          end
          env.merge(key => JSON.generate(merge(base, extra)))
        end

        # @api private
        def merge(base, extra)
          return extra unless base.is_a?(Hash) && extra.is_a?(Hash)

          out = base.dup
          extra.each { |k, v| out[k] = out.key?(k) ? merge(out[k], v) : v }
          out
        end
      end
    end
  end
end
