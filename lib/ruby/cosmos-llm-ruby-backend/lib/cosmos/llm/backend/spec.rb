# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # Version of the backend-file envelope ({BackendSet}) this gem reads.
      BACKEND_SET_V = 1

      # The placeholders an {ArgRule} may use.
      PLACEHOLDERS = %w[model prompt prompt_file resume_id session_id cwd dir image mcp_arg policy_arg system_prompt
                        effort].freeze

      # The placeholders that repeat the rule once per value.
      REPEATING = %w[dir image mcp_arg policy_arg].freeze

      # The stream formats a spec may name. Mirrors the Rust +StreamFormat+.
      STREAM_FORMATS = %i[claude_stream_json codex_json opencode_json gemini_stream_json acp_json_rpc
                          codex_app_server pi_rpc plain].freeze

      # The formats whose prompt goes over a protocol the engine speaks with
      # the process (+PromptMethod::Protocol+).
      PROTOCOL_FORMATS = %i[acp_json_rpc codex_app_server pi_rpc].freeze

      # Prompt delivery methods, as in the Rust +PromptMethod+.
      PROMPT_METHODS = %i[stdin arg file protocol].freeze

      # What goes on stdin, as in the Rust +StdinFormat+.
      STDIN_FORMATS = %i[text stream_json].freeze

      # Whether a backend can run without its "don't ask" flags, as in the
      # Rust +ApprovalRouting+:
      #
      # - +:none+: without the flags it may act without asking, or wait on a
      #   prompt that never comes;
      # - +:denies+: without the flags its non-interactive mode refuses
      #   calls that need approval;
      # - +:routed+: it sends approval requests back to us (ACP, the Codex
      #   app-server), to be answered with a {Cosmos::Llm::Decision}.
      APPROVAL_ROUTINGS = %i[none denies routed].freeze

      # How external MCP servers reach the CLI (+-1132+).
      MCP_INJECTIONS = %i[none claude_mcp_json acp_merge opencode_env_content codex_config_args].freeze

      # Who chooses a backend's session id (+-1130+).
      RESUME_MODES = %i[none specify capture].freeze

      # How a {CapabilityProbe} decides.
      PROBE_METHODS = %i[help reject_check].freeze

      # How a {ModelSource} command's output is read.
      MODEL_LIST_FORMATS = %i[lines json].freeze

      # The kinds of {Condition}. +:isolated+ holds for an isolated turn
      # ({Turn#isolated}, -1032); +:no_tool_bundle+ when the turn hands the
      # backend no MCP servers, so a flag that drops every other server is
      # safe.
      CONDITION_TYPES = %i[capability not_capability unattended supervised resuming fresh steering isolated
                           no_tool_bundle].freeze

      # Helpers for reading the serde shape.
      # @api private
      module Wire
        module_function

        # @return [Hash] string keys
        def hash(value, what)
          raise ArgumentError, "#{what} must be an object, got #{value.class}" unless value.is_a?(Hash)

          value.transform_keys(&:to_s)
        end

        # @return [Symbol] one of +allowed+
        def enum(value, allowed, what)
          sym = value.to_s.to_sym
          raise ArgumentError, "unknown #{what} #{value.inspect}" unless allowed.include?(sym)

          sym
        end

        # @return [Array<String>]
        def strings(value, what)
          return [] if value.nil?
          raise ArgumentError, "#{what} must be an array" unless value.is_a?(Array)

          value.map(&:to_s).freeze
        end
      end

      # A model a backend accepts. +label+ is written only when it differs
      # from the id.
      ModelOption = Data.define(:id, :label) do
        def initialize(id:, label: nil)
          super(id: id.to_s, label: label&.to_s)
        end

        # @return [ModelOption]
        def self.from_h(hash)
          return new(id: hash) if hash.is_a?(String)

          hash = Wire.hash(hash, 'model')
          new(id: hash.fetch('id'), label: hash['label'])
        end

        # @return [Hash]
        def to_h = label ? { 'id' => id, 'label' => label } : { 'id' => id }
      end

      # Where a backend's model list comes from: a fixed list (+:static+),
      # or a command with a fallback list (+:command+).
      ModelSource = Data.define(:type, :models, :args, :format, :fallback) do
        def initialize(type: :static, models: [], args: [], format: nil, fallback: [])
          type = Wire.enum(type, %i[static command], 'model source')
          format = Wire.enum(format, MODEL_LIST_FORMATS, 'model list format') if type == :command
          super(type: type, models: models.map { |m| ModelOption.from_h(m.is_a?(ModelOption) ? m.to_h : m) }.freeze,
                args: Wire.strings(args, 'models.args'), format: format,
                fallback: fallback.map { |m| ModelOption.from_h(m.is_a?(ModelOption) ? m.to_h : m) }.freeze)
        end

        # @return [ModelSource]
        def self.from_h(hash)
          return new if hash.nil?

          hash = Wire.hash(hash, 'models')
          new(type: hash.fetch('type'), models: hash['models'] || [], args: hash['args'] || [],
              format: hash['format'], fallback: hash['fallback'] || [])
        end

        # Whether it is an empty static list (left out of a spec's {#to_h}).
        def empty? = type == :static && models.empty?

        # @return [Hash]
        def to_h
          return { 'type' => 'static', 'models' => models.map(&:to_h) } if type == :static

          hash = { 'type' => 'command', 'args' => args, 'format' => format.to_s }
          hash['fallback'] = fallback.map(&:to_h) unless fallback.empty?
          hash
        end
      end

      # The +auth_probe+ of a {BackendSpec}: a cheap, side-effect-free
      # command, and output fragments (case-insensitive) that mean "not
      # logged in" even when it exits 0.
      AuthProbe = Data.define(:args, :missing_patterns) do
        def initialize(args:, missing_patterns: [])
          super(args: Wire.strings(args, 'auth_probe.args'),
                missing_patterns: Wire.strings(missing_patterns, 'auth_probe.missing_patterns'))
        end

        # @return [AuthProbe, nil]
        def self.from_h(hash)
          return nil if hash.nil?

          hash = Wire.hash(hash, 'auth_probe')
          new(args: hash.fetch('args'), missing_patterns: hash['missing_patterns'] || [])
        end

        # @return [Hash]
        def to_h
          hash = { 'args' => args }
          hash['missing_patterns'] = missing_patterns unless missing_patterns.empty?
          hash
        end
      end

      # An optional flag to detect before using it. +:help+ looks for the
      # flag in the help output; +:reject_check+ passes the flag with a value
      # nothing accepts, for flags left out of +--help+.
      CapabilityProbe = Data.define(:capability, :flag, :probe_method) do
        def initialize(capability:, flag:, probe_method:)
          super(capability: capability.to_s, flag: flag.to_s,
                probe_method: Wire.enum(probe_method, PROBE_METHODS, 'probe method'))
        end

        # @return [CapabilityProbe]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'capabilities_probe entry')
          new(capability: hash.fetch('capability'), flag: hash.fetch('flag'), probe_method: hash.fetch('method'))
        end

        # @return [Hash]
        def to_h = { 'capability' => capability, 'flag' => flag, 'method' => probe_method.to_s }
      end

      # When an {ArgRule} applies. Tagged by +type+; +:capability+ and
      # +:not_capability+ carry a +name+.
      Condition = Data.define(:type, :name) do
        def initialize(type:, name: nil)
          type = Wire.enum(type, CONDITION_TYPES, 'condition')
          raise ArgumentError, "condition #{type} needs a name" if %i[capability not_capability].include?(type) && !name

          super(type: type, name: name&.to_s)
        end

        # @return [Condition]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'condition')
          new(type: hash.fetch('type'), name: hash['name'])
        end

        # @return [Hash]
        def to_h = name ? { 'type' => type.to_s, 'name' => name } : { 'type' => type.to_s }
      end

      # One step of the argument template: arguments with placeholders, and
      # conditions that must all hold for it to be emitted.
      ArgRule = Data.define(:args, :when) do
        def initialize(args:, when: [])
          conditions = binding.local_variable_get(:when)
          super(args: Wire.strings(args, 'args[].args'),
                when: conditions.map { |c| c.is_a?(Condition) ? c : Condition.from_h(c) }.freeze)
        end

        # @return [ArgRule]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'args entry')
          new(args: hash.fetch('args'), when: hash['when'] || [])
        end

        # The placeholder names the rule uses, in order, with repeats.
        #
        # @return [Array<String>]
        def placeholders
          args.flat_map do |arg|
            names = []
            rest = arg
            while (start = rest.index('{')) && (close = rest.index('}', start + 1))
              names << rest[(start + 1)...close]
              rest = rest[(close + 1)..]
            end
            names
          end
        end

        # @return [Hash]
        def to_h
          conditions = self.when
          conditions.empty? ? { 'args' => args } : { 'args' => args, 'when' => conditions.map(&:to_h) }
        end
      end

      # How the prompt reaches the CLI: methods most preferred first, the
      # stdin payload's format, and the largest prompt to put on the command
      # line (a platform default when nil).
      PromptDelivery = Data.define(:prompt_methods, :stdin_format, :max_arg_bytes) do
        def initialize(prompt_methods: [:stdin], stdin_format: :text, max_arg_bytes: nil)
          super(prompt_methods: prompt_methods.map { |m| Wire.enum(m, PROMPT_METHODS, 'prompt method') }.freeze,
                stdin_format: Wire.enum(stdin_format, STDIN_FORMATS, 'stdin format'),
                max_arg_bytes: max_arg_bytes&.then { Integer(_1) })
        end

        # @return [PromptDelivery]
        def self.from_h(hash)
          return new if hash.nil?

          hash = Wire.hash(hash, 'prompt_delivery')
          new(prompt_methods: hash.fetch('methods'), stdin_format: hash['stdin_format'] || :text,
              max_arg_bytes: hash['max_arg_bytes'])
        end

        # @return [Hash]
        def to_h
          hash = { 'methods' => prompt_methods.map(&:to_s), 'stdin_format' => stdin_format.to_s }
          hash['max_arg_bytes'] = max_arg_bytes if max_arg_bytes
          hash
        end
      end

      # How a backend continues a session (+-1130+): who chooses the session
      # id, and error-text fragments (case-insensitive) that mean the session
      # asked for no longer exists, a fallback for CLIs without a structured
      # signal ({ResumeFailure}).
      ResumeSpec = Data.define(:mode, :rejected_patterns) do
        def initialize(mode: :none, rejected_patterns: [])
          super(mode: Wire.enum(mode, RESUME_MODES, 'resume mode'),
                rejected_patterns: Wire.strings(rejected_patterns, 'resume.rejected_patterns'))
        end

        # @return [ResumeSpec]
        def self.from_h(hash)
          return new if hash.nil?

          hash = Wire.hash(hash, 'resume')
          new(mode: hash['mode'] || :none, rejected_patterns: hash['rejected_patterns'] || [])
        end

        # @return [Boolean]
        def none? = mode == :none

        # @return [Hash]
        def to_h
          hash = { 'mode' => mode.to_s }
          hash['rejected_patterns'] = rejected_patterns unless rejected_patterns.empty?
          hash
        end
      end

      # How a CLI takes more input while a turn runs (+-1131+): +:none+,
      # +:stdin_jsonl+, or +:rpc+ with a +method+ (an ACP request). Mirrors
      # the Rust +Steering+ (+tests/golden/steering.json+); see
      # {SteerHandle}.
      Steering = Data.define(:type, :rpc_method) do
        def initialize(type: :none, rpc_method: nil)
          type = Wire.enum(type, %i[none stdin_jsonl rpc], 'steering')
          super(type: type, rpc_method: rpc_method&.to_s)
        end

        # @return [Steering]
        def self.from_h(hash)
          return new if hash.nil?

          hash = Wire.hash(hash, 'steering')
          new(type: hash.fetch('type'), rpc_method: hash['method'])
        end

        # @return [Boolean]
        def none? = type == :none

        # @return [Hash]
        def to_h = type == :rpc ? { 'type' => 'rpc', 'method' => rpc_method.to_s } : { 'type' => type.to_s }
      end

      # One coding-agent CLI, as data. Mirrors the Rust +BackendSpec+
      # (+cosmos-llm-backend/src/spec.rs+); {#to_h} is its serde shape, so a
      # spec read from +data/backends.json+ writes back the same JSON.
      #
      # It has no behaviour of its own: {Detector} probes every spec the same
      # way and {Planner} builds every command line the same way, so adding a
      # CLI means adding data, not code.
      #
      # == Argument templates
      #
      # {#args} is a list of {ArgRule}s, rendered in order. A rule is emitted
      # when all of its conditions hold and every placeholder it names has a
      # value:
      #
      #   {model}        the turn's model, unless absent or "default"
      #   {prompt}       the prompt, only when it is delivered as an argument
      #   {prompt_file}  the prompt file's path, only when delivered by file
      #   {resume_id}    the stored session to continue
      #   {session_id}   a new session id the caller chose
      #   {cwd}          the working directory
      #   {dir}          each extra directory; the rule repeats once per directory
      #   {image}        each image path; the rule repeats once per image
      #   {mcp_arg}      each MCP lowering argument (-1132, {Mcp.lower})
      #   {policy_arg}   each tool-policy lowering argument (-1031,
      #                  {Policy.lower}); the rule repeats once per argument
      #   {system_prompt} {Turn#system_prompt}; without a rule for it, the
      #                  system prompt goes at the top of the prompt
      #   {effort}       {Turn#effort}; without a rule for it, it is not sent
      #
      # Substitution is a single pass, so a prompt that contains +{model}+ is
      # passed through untouched.
      #
      # @example
      #   spec = Cosmos::Llm::Backend::BackendSpec.from_h(
      #     'id' => 'echo', 'bins' => ['echo-agent'], 'args' => [{ 'args' => ['{prompt}'] }],
      #     'prompt_delivery' => { 'methods' => ['arg'] }, 'stream_format' => 'plain'
      #   )
      #   spec.validate # => []
      #
      # +tool_policy+ is a {ToolPolicySpec}: how the CLI expresses a
      # {ToolPolicy} (-1031). Without one, a policy is refused.
      BackendSpec = Data.define(:id, :name, :bins, :version_args, :auth_probe, :models, :help_args,
                                :probe_args_prefix, :capabilities_probe, :args, :prompt_delivery, :stream_format,
                                :approvals, :mcp_injection, :tool_policy, :resume, :steering, :env) do
        def initialize(id:, bins:, args:, stream_format:, name: '', version_args: ['--version'], auth_probe: nil,
                       models: ModelSource.new, help_args: ['--help'], probe_args_prefix: [], capabilities_probe: [],
                       prompt_delivery: PromptDelivery.new, approvals: :none, mcp_injection: :none, tool_policy: nil,
                       resume: ResumeSpec.new, steering: Steering.new, env: {})
          super(id: id.to_s, name: name.to_s, bins: Wire.strings(bins, 'bins'),
                version_args: Wire.strings(version_args, 'version_args'), auth_probe: auth_probe, models: models,
                help_args: Wire.strings(help_args, 'help_args'),
                probe_args_prefix: Wire.strings(probe_args_prefix, 'probe_args_prefix'),
                capabilities_probe: capabilities_probe.freeze, args: args.freeze, prompt_delivery: prompt_delivery,
                stream_format: Wire.enum(stream_format, STREAM_FORMATS, 'stream format'),
                approvals: Wire.enum(approvals, APPROVAL_ROUTINGS, 'approval routing'),
                mcp_injection: Wire.enum(mcp_injection, MCP_INJECTIONS, 'mcp injection'),
                tool_policy: tool_policy.is_a?(Hash) ? ToolPolicySpec.from_h(tool_policy) : tool_policy, resume: resume,
                steering: steering, env: env.to_h { |k, v| [k.to_s, v.to_s] }.freeze)
        end

        # Reads the serde shape.
        #
        # @param hash [Hash] string or symbol keys
        # @return [BackendSpec]
        # @raise [ArgumentError, KeyError] when it is not a spec (an unknown
        #   stream format from a newer file, a missing field)
        def self.from_h(hash)
          h = Wire.hash(hash, 'backend spec')
          new(id: h.fetch('id'), name: h['name'] || '', bins: h.fetch('bins'),
              version_args: h['version_args'] || ['--version'], auth_probe: AuthProbe.from_h(h['auth_probe']),
              models: ModelSource.from_h(h['models']), help_args: h['help_args'] || ['--help'],
              probe_args_prefix: h['probe_args_prefix'] || [],
              capabilities_probe: (h['capabilities_probe'] || []).map { |p| CapabilityProbe.from_h(p) },
              args: h.fetch('args').map { |r| ArgRule.from_h(r) },
              prompt_delivery: PromptDelivery.from_h(h['prompt_delivery']), stream_format: h.fetch('stream_format'),
              approvals: h['approvals'] || :none, mcp_injection: h['mcp_injection'] || :none,
              tool_policy: ToolPolicySpec.from_h(h['tool_policy']), resume: ResumeSpec.from_h(h['resume']),
              steering: Steering.from_h(h['steering']), env: h['env'] || {})
        end

        # The display name, falling back to the id.
        #
        # @return [String]
        def display_name = name.empty? ? id : name

        # The arguments added only under +:unattended+: the CLI's "don't
        # ask" flags.
        #
        # @return [Array<String>]
        def headless_args
          args.select { |r| r.when.any? { |c| c.type == :unattended } }.flat_map(&:args)
        end

        # Whether the prompt goes over a protocol rather than the command line.
        def protocol? = PROTOCOL_FORMATS.include?(stream_format)

        # Checks for mistakes the engine would otherwise only find at launch
        # time. The same checks, in the same words, as the Rust +validate+.
        #
        # @return [Array<String>] every problem found; empty when valid
        def validate
          errors = []
          errors << 'id is empty' if id.strip.empty?
          errors << 'bins names no executable' if bins.all? { |b| b.strip.empty? }
          used = validate_args(errors)
          if mcp_injection == :codex_config_args && !used.include?('mcp_arg')
            errors << 'mcp_injection codex_config_args but no rule uses {mcp_arg}'
          end
          validate_policy(errors, used)
          validate_delivery(errors, used)
          validate_steering(errors)
          errors
        end

        # @return [Hash] the serde shape
        def to_h
          hash = { 'id' => id }
          hash['name'] = name unless name.empty?
          hash['bins'] = bins
          hash['version_args'] = version_args
          hash['auth_probe'] = auth_probe.to_h if auth_probe
          hash['models'] = models.to_h unless models.empty?
          hash['help_args'] = help_args
          hash['probe_args_prefix'] = probe_args_prefix unless probe_args_prefix.empty?
          hash['capabilities_probe'] = capabilities_probe.map(&:to_h) unless capabilities_probe.empty?
          hash['args'] = args.map(&:to_h)
          hash['prompt_delivery'] = prompt_delivery.to_h
          hash['stream_format'] = stream_format.to_s
          hash['approvals'] = approvals.to_s
          hash['mcp_injection'] = mcp_injection.to_s unless mcp_injection == :none
          hash['tool_policy'] = tool_policy.to_h if tool_policy
          hash['resume'] = resume.to_h unless resume.none?
          hash['steering'] = steering.to_h unless steering.none?
          hash['env'] = env unless env.empty?
          hash
        end

        private

        def validate_args(errors)
          used = []
          args.each_with_index do |rule, i|
            names = rule.placeholders
            names.each { |n| errors << "args[#{i}]: unknown placeholder {#{n}}" unless PLACEHOLDERS.include?(n) }
            repeating = REPEATING.select { |r| names.include?(r) }
            errors << "args[#{i}]: more than one repeating placeholder (#{repeating.join(', ')})" if repeating.size > 1
            rule.when.each do |c|
              next unless %i[capability not_capability].include?(c.type)
              next if capabilities_probe.any? { |p| p.capability == c.name }

              errors << "args[#{i}]: capability #{c.name.inspect} is never probed"
            end
            used.concat(names)
          end
          used
        end

        def validate_policy(errors, used)
          if tool_policy
            errors.concat(tool_policy.problems)
            if tool_policy.uses_args? && !used.include?('policy_arg')
              errors << 'tool_policy renders arguments but no rule uses {policy_arg}'
            end
          elsif used.include?('policy_arg')
            errors << 'a rule uses {policy_arg} but there is no tool_policy'
          end
        end

        def validate_delivery(errors, used)
          methods = prompt_delivery.prompt_methods
          errors << 'prompt_delivery.methods is empty' if methods.empty?
          { arg: 'prompt', file: 'prompt_file' }.each do |method, placeholder|
            next unless methods.include?(method) && !used.include?(placeholder)

            errors << "prompt_delivery allows #{method.to_s.capitalize} but no rule uses {#{placeholder}}"
          end
          if protocol? && methods != [:protocol]
            errors << "stream_format #{stream_format} needs prompt_delivery.methods [protocol]"
          elsif methods.include?(:protocol) && !protocol?
            errors << "prompt_delivery allows Protocol but stream_format #{stream_format} has no protocol"
          end
        end

        def validate_steering(errors)
          case steering.type
          when :stdin_jsonl
            if protocol? || !prompt_delivery.prompt_methods.include?(:stdin)
              errors << 'steering stdin_jsonl needs prompt_delivery.methods to allow stdin'
            end
          when :rpc
            if !%i[acp_json_rpc pi_rpc].include?(stream_format)
              errors << 'steering rpc needs stream_format acp_json_rpc or pi_rpc'
            elsif steering.rpc_method.to_s.strip.empty?
              errors << 'steering rpc has no method'
            end
          end
          return unless steering.none? && args.any? { |r| r.when.any? { |c| c.type == :steering } }

          errors << 'a rule uses the steering condition but steering is none'
        end
      end

      # A file of backend specs: the top-level shape of +data/backends.json+
      # and of user config.
      BackendSet = Data.define(:v, :backends) do
        def initialize(backends:, v: BACKEND_SET_V)
          super(v: Integer(v), backends: backends.freeze)
        end

        # @return [BackendSet]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'backend set')
          new(v: hash.fetch('v'), backends: hash.fetch('backends').map { |b| BackendSpec.from_h(b) })
        end

        # @return [Hash]
        def to_h = { 'v' => v, 'backends' => backends.map(&:to_h) }
      end
    end
  end
end
