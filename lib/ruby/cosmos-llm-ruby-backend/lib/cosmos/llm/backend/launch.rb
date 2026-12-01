# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'tmpdir'

module Cosmos
  module Llm
    module Backend
      # Whether the backend may act without asking. Mirrors the Rust
      # +Posture+:
      #
      # - +:supervised+ (the default): no "don't ask" flags. A backend that
      #   may act or hang without them (+approvals: none+) is refused, and
      #   one that cannot route approvals back (+approvals: denies+) is
      #   refused for a turn that uses tools.
      # - +:unattended+: pass the CLI's "don't ask" flags. The caller accepts
      #   that the agent runs tools with the CLI's own authority.
      POSTURES = %i[supervised unattended].freeze

      # One turn to hand to a backend. Mirrors the Rust +Turn+; {#to_h} is
      # its serde shape (+tests/golden/turn.json+). A new turn is supervised
      # and uses tools. +steer+ keeps an input channel open for mid-turn
      # messages when the spec has one ({BackendSpec#steering}, -1131);
      # {Runner.run} sets it when given a {SteerHandle}. +tools+ is the
      # {Mcp::ToolBundle} of MCP servers the backend gets for this turn
      # (-1132), lowered by its spec's +mcp_injection+.
      #
      # - +tool_policy+: a {ToolPolicy}, what the agent may use (-1031): the
      #   grants and nothing else, lowered by the spec's +tool_policy+. A
      #   supervised tool-using turn with a policy is accepted by a backend
      #   that denies on its own. {Planner.plan} refuses a policy until a
      #   canary has passed for it ({Detected#verified_policies}).
      # - +isolated+: run as a model call, not in the user's agent setup
      #   (-1032): no user settings, global instructions, hooks or MCP
      #   servers, and no saved session, as far as the spec's +isolated+
      #   rules can say. With an empty +cwd+ the turn runs in a fresh empty
      #   directory, removed afterwards.
      # - +system_prompt+: through the spec's +{system_prompt}+ rule when it
      #   has one and the text fits on the command line, else at the top of
      #   the prompt.
      # - +effort+: reasoning effort (+low+, +high+, ...), through the
      #   spec's +{effort}+ rule. Ignored by a spec without one.
      #
      # @example
      #   Cosmos::Llm::Backend::Turn.new(prompt: 'fix the failing test', cwd: '/tmp/repo', model: 'sonnet')
      Turn = Data.define(:prompt, :cwd, :model, :images, :extra_dirs, :resume_session_id, :new_session_id,
                         :uses_tools, :posture, :steer, :tools, :tool_policy, :isolated, :system_prompt, :effort) do
        def initialize(prompt:, cwd:, model: nil, images: [], extra_dirs: [], resume_session_id: nil,
                       new_session_id: nil, uses_tools: true, posture: :supervised, steer: false,
                       tools: Mcp::ToolBundle.new, tool_policy: nil, isolated: false, system_prompt: nil, effort: nil)
          super(prompt: prompt.to_s, cwd: cwd.to_s, model: model&.to_s, images: images.map(&:to_s).freeze,
                extra_dirs: extra_dirs.map(&:to_s).freeze, resume_session_id: resume_session_id&.to_s,
                new_session_id: new_session_id&.to_s, uses_tools: uses_tools ? true : false,
                posture: Wire.enum(posture, POSTURES, 'posture'), steer: steer ? true : false,
                tools: tools.is_a?(Mcp::ToolBundle) ? tools : Mcp::ToolBundle.from_h(tools),
                tool_policy: tool_policy.is_a?(Hash) ? ToolPolicy.from_h(tool_policy) : tool_policy,
                isolated: isolated ? true : false, system_prompt: system_prompt&.to_s, effort: effort&.to_s)
        end

        # @return [Turn]
        def self.from_h(hash)
          h = Wire.hash(hash, 'turn')
          new(prompt: h.fetch('prompt'), cwd: h.fetch('cwd'), model: h['model'], images: h['images'] || [],
              extra_dirs: h['extra_dirs'] || [], resume_session_id: h['resume_session_id'],
              new_session_id: h['new_session_id'], uses_tools: h.fetch('uses_tools', true),
              posture: h['posture'] || :supervised, steer: h['steer'], tools: h['tools'] || {},
              tool_policy: h['tool_policy'], isolated: h['isolated'], system_prompt: h['system_prompt'],
              effort: h['effort'])
        end

        # Whether the turn continues a stored session.
        def resuming? = !resume_session_id.nil?

        # @return [Hash] the serde shape
        def to_h
          hash = { 'prompt' => prompt, 'cwd' => cwd }
          hash['model'] = model if model
          hash['images'] = images unless images.empty?
          hash['extra_dirs'] = extra_dirs unless extra_dirs.empty?
          hash['resume_session_id'] = resume_session_id if resume_session_id
          hash['new_session_id'] = new_session_id if new_session_id
          hash['uses_tools'] = uses_tools
          hash['posture'] = posture.to_s
          hash['steer'] = true if steer
          hash['tools'] = tools.to_h unless tools.empty?
          hash['tool_policy'] = tool_policy.to_h if tool_policy
          hash['isolated'] = true if isolated
          hash['system_prompt'] = system_prompt if system_prompt
          hash['effort'] = effort if effort
          hash
        end
      end

      # A prompt file to write before spawning, and remove afterwards.
      PromptFile = Data.define(:path, :contents) do
        # @return [PromptFile]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'prompt_file')
          new(path: hash.fetch('path'), contents: hash.fetch('contents'))
        end

        # @return [Hash]
        def to_h = { 'path' => path, 'contents' => contents }
      end

      # The parts of a {Turn} a protocol backend receives over its protocol
      # rather than on the command line: for the ACP client ({Acp}) and the
      # Codex app-server and pi drivers ({CodexApp}, {PiRpc}).
      #
      # +fallback_prompt+ is sent instead of +prompt+ when the session to
      # resume cannot be loaded and a new one is made: the prompt with the
      # full transcript ({Resume.run}, -1130). +mcp_servers+ is the ACP
      # +mcpServers+ for +session/new+ and +session/load+, already in wire
      # form ({Mcp.lower}).
      ProtocolTurn = Data.define(:prompt, :model, :images, :resume_session_id, :posture, :fallback_prompt,
                                 :mcp_servers) do
        def initialize(prompt:, model: nil, images: [], resume_session_id: nil, posture: :supervised,
                       fallback_prompt: nil, mcp_servers: [])
          super(prompt: prompt, model: model, images: images, resume_session_id: resume_session_id, posture: posture,
                fallback_prompt: fallback_prompt, mcp_servers: JSON.parse(JSON.generate(mcp_servers)).freeze)
        end

        # @return [ProtocolTurn]
        def self.from_h(hash)
          h = Wire.hash(hash, 'protocol')
          new(prompt: h.fetch('prompt'), model: h['model'], images: h['images'] || [],
              resume_session_id: h['resume_session_id'], posture: (h['posture'] || :supervised).to_sym,
              fallback_prompt: h['fallback_prompt'], mcp_servers: h['mcp_servers'] || [])
        end

        # @return [Hash]
        def to_h
          hash = { 'prompt' => prompt }
          hash['model'] = model if model
          hash['images'] = images unless images.empty?
          hash['resume_session_id'] = resume_session_id if resume_session_id
          hash['posture'] = posture.to_s
          hash['fallback_prompt'] = fallback_prompt if fallback_prompt
          hash['mcp_servers'] = mcp_servers unless mcp_servers.empty?
          hash
        end
      end

      # A command ready to spawn. Mirrors the Rust +Invocation+; {#to_h} is
      # its serde shape (+tests/golden/invocation.json+). With no +stdin+
      # payload, stdin is closed at once. +steering+ is the input channel
      # kept open for steering: with +stdin_jsonl+ stdin stays open after
      # the prompt line. +files+ are written into the working directory
      # before spawning and put back afterwards (the MCP lowering's
      # +.mcp.json+, {Mcp.write_files}). +mcp_config+, a Ruby addition, is
      # a private file outside it that a Claude Code run reads with
      # +--mcp-config+, removed afterwards ({Planner::CLAUDE_MCP_MODES}).
      #
      # +scratch_files+ are {PromptFile}s written at absolute paths before
      # spawning, refusing one that exists, and removed afterwards (the
      # Gemini policy file). +temp_cwd+ says +cwd+ is a fresh directory made
      # for this run (an isolated turn with no working directory): created
      # empty before spawning and removed with its contents afterwards.
      # +policy+ is the digest of the {ToolPolicy} applied, if any.
      Invocation = Data.define(:backend, :program, :args, :cwd, :env, :prompt_method, :stdin, :prompt_file,
                               :protocol, :resuming, :steering, :files, :scratch_files, :temp_cwd, :policy,
                               :mcp_config) do
        def initialize(backend:, program:, args:, cwd:, prompt_method:, env: {}, stdin: nil, prompt_file: nil,
                       protocol: nil, resuming: false, steering: Steering.new, files: [], scratch_files: [],
                       temp_cwd: false, policy: nil, mcp_config: nil)
          super(backend: backend.to_s, program: program.to_s, args: args.map(&:to_s).freeze, cwd: cwd.to_s,
                env: env.to_h { |k, v| [k.to_s, v.to_s] }.freeze,
                prompt_method: Wire.enum(prompt_method, PROMPT_METHODS, 'prompt method'), stdin: stdin,
                prompt_file: prompt_file, protocol: protocol, resuming: resuming ? true : false,
                steering: steering.is_a?(Steering) ? steering : Steering.from_h(steering),
                files: files.map { |f| f.is_a?(Mcp::InjectedFile) ? f : Mcp::InjectedFile.from_h(f) }.freeze,
                scratch_files: scratch_files.map { |f| f.is_a?(PromptFile) ? f : PromptFile.from_h(f) }.freeze,
                temp_cwd: temp_cwd ? true : false, policy: policy&.to_s, mcp_config: mcp_config)
        end

        # @return [Invocation]
        def self.from_h(hash)
          h = Wire.hash(hash, 'invocation')
          new(backend: h.fetch('backend'), program: h.fetch('program'), args: h.fetch('args'), cwd: h.fetch('cwd'),
              env: h['env'] || {}, prompt_method: h.fetch('prompt_method'), stdin: h['stdin'],
              prompt_file: h['prompt_file'] && PromptFile.from_h(h['prompt_file']),
              protocol: h['protocol'] && ProtocolTurn.from_h(h['protocol']), resuming: h['resuming'],
              steering: h['steering'], files: h['files'] || [], scratch_files: h['scratch_files'] || [],
              temp_cwd: h['temp_cwd'], policy: h['policy'],
              mcp_config: h['mcp_config'] && PromptFile.from_h(h['mcp_config']))
        end

        # @return [Hash] the serde shape
        def to_h
          hash = { 'backend' => backend, 'program' => program, 'args' => args, 'cwd' => cwd }
          hash['env'] = env.sort.to_h unless env.empty?
          hash['prompt_method'] = prompt_method.to_s
          hash['stdin'] = stdin if stdin
          hash['prompt_file'] = prompt_file.to_h if prompt_file
          hash['protocol'] = protocol.to_h if protocol
          hash['resuming'] = true if resuming
          hash['steering'] = steering.to_h unless steering.none?
          hash['files'] = files.map(&:to_h) unless files.empty?
          hash['scratch_files'] = scratch_files.map(&:to_h) unless scratch_files.empty?
          hash['temp_cwd'] = true if temp_cwd
          hash['policy'] = policy if policy
          hash['mcp_config'] = mcp_config.to_h if mcp_config
          hash
        end
      end

      # Why a turn cannot be launched.
      class LaunchError < StandardError
        # @return [String] the backend's id
        attr_reader :backend

        def initialize(backend, message)
          @backend = backend
          super(message)
        end
      end

      # Detection did not find a working executable.
      class BackendUnavailable < LaunchError
        def initialize(backend) = super(backend, "backend #{backend.inspect} is not available")
      end

      # The posture rules refuse this backend for this turn.
      class PostureRefused < LaunchError
        # @return [String]
        attr_reader :reason

        def initialize(backend, reason)
          @reason = reason
          super(backend, "backend #{backend.inspect} refused under supervised posture: #{reason}")
        end
      end

      # No delivery method the spec allows can carry a prompt this size.
      class PromptTooLarge < LaunchError
        # @return [Integer]
        attr_reader :bytes

        def initialize(backend, bytes)
          @bytes = bytes
          super(backend, "prompt of #{bytes} bytes does not fit any delivery method of #{backend.inspect}")
        end
      end

      # The turn has images and the spec has no +{image}+ rule.
      class ImagesUnsupported < LaunchError
        def initialize(backend) = super(backend, "backend #{backend.inspect} cannot take images")
      end

      # The turn's tool bundle cannot be handed to this backend
      # ({Mcp::McpError} in +error+).
      class McpRefused < LaunchError
        # @return [Mcp::McpError]
        attr_reader :error

        def initialize(backend, error)
          @error = error
          super(backend, "backend #{backend.inspect} cannot take this turn's MCP servers: #{error.message}")
        end
      end

      # The turn's {ToolPolicy} cannot be applied to this backend
      # ({PolicyError} in +error+). Rust: +LaunchError::Policy+.
      class PolicyRefused < LaunchError
        # @return [PolicyError]
        attr_reader :error

        def initialize(backend, error)
          @error = error
          super(backend, "backend #{backend.inspect} refused the tool policy: #{error.message}")
        end
      end

      # No canary has shown that the policy holds on this executable
      # ({Verify}). Run one, or plan with +allow_unverified_policy: true+ to
      # take the CLI's word.
      class PolicyUnverified < LaunchError
        # @return [String] the policy's {ToolPolicy#digest}
        attr_reader :digest

        def initialize(backend, digest)
          @digest = digest
          super(backend, "backend #{backend.inspect}: tool policy #{digest} has not been verified on this executable")
        end
      end

      # The turn asks for something that does not make sense (an isolated
      # turn that resumes, an effort that is not a plain word). Rust:
      # +LaunchError::Invalid+.
      class InvalidTurn < LaunchError
        # @return [String]
        attr_reader :reason

        def initialize(backend, reason)
          @reason = reason
          super(backend, "backend #{backend.inspect}: #{reason}")
        end
      end

      # +:file+ delivery was chosen but no directory was given for it.
      class NoPromptDir < LaunchError
        def initialize(backend) = super(backend, "backend #{backend.inspect} needs a prompt file directory")
      end

      # Turning a spec, a detection result and a turn into a command line.
      # Mirrors the Rust +launch+ module.
      #
      # {.plan} is pure: it returns an {Invocation}, which is data, and
      # spawns nothing. That keeps argument building testable and lets a
      # caller show or log exactly what would run.
      module Planner
        # Linux caps one argument at 128 KiB (+MAX_ARG_STRLEN+).
        MAX_ARG_STRLEN = 128 * 1024
        # Linux's +ARG_MAX+ is usually 2 MiB with the environment; keep the
        # arguments to half of it.
        MAX_TOTAL_ARGS = 1024 * 1024

        # How a Claude Code run gets its MCP servers (+claude_mcp:+), for a
        # spec whose +mcp_injection+ is +claude_mcp_json+:
        #
        # - +:strict_config+ (the default): the lowering's +.mcp.json+
        #   contents go to a private file outside the working directory
        #   ({Invocation#mcp_config}), passed as
        #   +--mcp-config <file> --strict-mcp-config+ after the other
        #   arguments. Concurrent runs do not share it, nothing in the
        #   project changes, and the run sees only the bundle's servers.
        # - +:mcp_json+: as in Rust, merged into the working directory's
        #   +.mcp.json+ and put back after the run ({Invocation#files}).
        CLAUDE_MCP_MODES = %i[strict_config mcp_json].freeze

        module_function

        # Checks the posture rules without building anything.
        #
        # @param spec [BackendSpec]
        # @param turn [Turn]
        # @return [nil]
        # @raise [PostureRefused]
        def check_posture(spec, turn)
          if turn.tool_policy
            if turn.posture == :unattended
              raise PolicyRefused.new(spec.id, PolicyError.invalid(
                                                 "unattended posture passes the CLI's don't-ask flags, which " \
                                                 'would override the policy'
                                               ))
            end
            raise PolicyRefused.new(spec.id, PolicyError.unsupported) unless spec.tool_policy

            # The CLI denies anything not granted, on its own.
            return
          end
          return if turn.posture == :unattended

          reason = case spec.approvals
                   when :routed then return
                   when :none then 'it may act without asking, or wait on a prompt, unless run unattended'
                   else
                     return unless turn.uses_tools

                     'it cannot route tool approvals back; pass posture: :unattended or a turn without tools'
                   end
          raise PostureRefused.new(spec.id, reason)
        end

        # Builds the command for a turn. The prompt goes by the first method
        # the spec allows that fits, so a prompt too big for the command line
        # falls through to stdin or a file.
        #
        # @param spec [BackendSpec]
        # @param detected [Detected]
        # @param turn [Turn]
        # @param prompt_dir [String, nil] where prompt files go; required for
        #   +:file+. A Claude MCP config file goes there too, or to
        #   +Dir.tmpdir+.
        # @param claude_mcp [Symbol] one of {CLAUDE_MCP_MODES}
        # @param allow_unverified_policy [Boolean] apply a tool policy without
        #   a passed canary, taking the CLI's word that its flags still mean
        #   what the spec says. For tests, and for the canary itself. A
        #   policy file goes beside the prompt files, or to +Dir.tmpdir+.
        # @return [Invocation]
        # @raise [LaunchError]
        # @example
        #   reg = Cosmos::Llm::Backend::Registry.builtin
        #   found = Cosmos::Llm::Backend::Detected.assume('claude', '/usr/bin/claude')
        #   turn = Cosmos::Llm::Backend::Turn.new(prompt: 'hello', cwd: '/tmp', posture: :unattended)
        #   Cosmos::Llm::Backend::Planner.plan(reg['claude'], found, turn).stdin # => "hello"
        def plan(spec, detected, turn, prompt_dir: nil, claude_mcp: :strict_config, allow_unverified_policy: false)
          raise BackendUnavailable, spec.id unless detected.available && detected.path

          check_posture(spec, turn)
          check_turn(spec, turn)
          mcp = lower_tools(spec, turn)
          policy, digest = lower_policy(spec, detected, turn, prompt_dir, allow_unverified_policy)
          max_arg = spec.prompt_delivery.max_arg_bytes || default_max_arg_bytes
          # The turn as the command line sees it: the system prompt folded
          # into the prompt when it cannot go on its own, and a fresh
          # directory for an isolated turn with none.
          turn, system_arg = fold_system_prompt(spec, turn, max_arg)
          temp_cwd = turn.isolated && turn.cwd.empty?
          turn = turn.with(cwd: scratch_path(nil, spec.id, 'turn', '')) if temp_cwd
          extras = { mcp_args: mcp.args, policy_args: policy.args, system_prompt: system_arg }
          inv = plan_delivery(spec, detected, turn, prompt_dir, mcp, extras, max_arg)
          inv = apply_mcp(inv, spec, mcp, claude_mcp, prompt_dir)
          env = policy.env_json.reduce(inv.env) { |e, (key, value)| Policy.merge_env_json(e, key, value) }
          inv.with(env: env, scratch_files: inv.scratch_files + policy.files, policy: digest, temp_cwd: temp_cwd)
        end

        # The first delivery method that fits.
        # @api private
        def plan_delivery(spec, detected, turn, prompt_dir, mcp, extras, max_arg)
          protocol = spec.prompt_delivery.prompt_methods.include?(:protocol)
          if !turn.images.empty? && !protocol && spec.args.none? { |r| r.placeholders.include?('image') }
            raise ImagesUnsupported, spec.id
          end

          steering = steering_of(spec, turn)
          # Steering by stdin sends the prompt the same way, as the first line.
          methods = steering.type == :stdin_jsonl ? [:stdin] : spec.prompt_delivery.prompt_methods
          methods.each do |method|
            inv = attempt(spec, detected, turn, method, max_arg, prompt_dir, mcp, extras)
            return inv.with(steering: steering) if inv
          end
          raise PromptTooLarge.new(spec.id, turn.prompt.bytesize)
        end

        # Refuses a turn that contradicts itself.
        # @api private
        def check_turn(spec, turn)
          if turn.isolated && turn.resuming?
            raise InvalidTurn.new(spec.id, 'an isolated turn keeps no session, so it cannot resume one')
          end
          return if turn.effort.nil? || turn.effort.match?(/\A[A-Za-z0-9_-]+\z/)

          raise InvalidTurn.new(spec.id, 'effort must be a plain word such as `high`')
        end

        # The turn with its system prompt at the top of the prompt, unless
        # the spec has a +{system_prompt}+ rule and it fits there.
        #
        # @return [Array(Turn, String)] the turn, and the argument for
        #   +{system_prompt}+ (nil when folded)
        # @api private
        def fold_system_prompt(spec, turn, max_arg)
          sys = turn.system_prompt
          return [turn, nil] if sys.nil?

          has_rule = spec.args.any? { |r| r.placeholders.include?('system_prompt') }
          return [turn, sys] if has_rule && sys.bytesize <= max_arg
          return [turn, nil] if sys.strip.empty?

          [turn.with(prompt: "#{sys.rstrip}\n\n#{turn.prompt}"), nil]
        end

        # The policy a turn runs under, lowered, and its digest.
        #
        # An explicit {Turn#tool_policy} must lower exactly and, unless
        # +allow_unverified+, have passed a canary. A supervised turn without
        # tools and without a policy gets an empty one when the spec can
        # express it, so "no tools" removes the CLI's built-in tools rather
        # than only refusing the turn's approvals; a spec that cannot express
        # it runs the turn as before.
        #
        # @return [Array(PolicyLowered, String)] the lowering and the digest
        #   (nil when no policy applies)
        # @api private
        def lower_policy(spec, detected, turn, prompt_dir, allow_unverified)
          none = [PolicyLowered.new, nil]
          return none unless spec.tool_policy

          scratch = scratch_path(prompt_dir, spec.id, 'policy', '.toml')
          if turn.tool_policy
            begin
              lowered = Policy.lower(turn.tool_policy, spec.tool_policy, turn.tools, scratch)
            rescue PolicyError => e
              raise PolicyRefused.new(spec.id, e)
            end
            digest = turn.tool_policy.digest
            raise PolicyUnverified.new(spec.id, digest) unless allow_unverified || detected.policy_verified?(digest)

            return [lowered, digest]
          end
          return none if turn.uses_tools || turn.posture != :supervised

          empty = ToolPolicy.new
          begin
            [Policy.lower(empty, spec.tool_policy, turn.tools, scratch), empty.digest]
          rescue PolicyError
            none
          end
        end

        # A path for a file or directory made for one run: under +dir+, or
        # +Dir.tmpdir+.
        #
        # @return [String]
        # @api private
        def scratch_path(dir, id, what, ext)
          File.join(dir || Dir.tmpdir, "cosmos-#{what}-#{id}-#{Process.pid}-#{SecureRandom.hex(6)}#{ext}")
        end

        # The invocation for one delivery method, or nil when the prompt does
        # not fit it.
        # @api private
        def attempt(spec, detected, turn, method, max_arg, prompt_dir, mcp = Mcp::McpLowering.new, extras = {})
          extras = { mcp_args: mcp.args }.merge(extras)
          build = ->(**kw) { build(spec, detected, turn, method, **extras, **kw) }
          case method
          when :protocol
            servers = mcp.protocol_fields['mcpServers']
            build.call.with(protocol: protocol_turn(turn).with(mcp_servers: servers.is_a?(Array) ? servers : []))
          when :stdin
            stream_json = spec.prompt_delivery.stdin_format == :stream_json ||
                          steering_of(spec, turn).type == :stdin_jsonl
            payload = stream_json ? stream_json_user_message(turn.prompt) : turn.prompt
            build.call(stdin: payload)
          when :arg
            return nil if turn.prompt.bytesize > max_arg

            inv = build.call(prompt_arg: turn.prompt)
            fits_command_line?(inv.program, inv.args) ? inv : nil
          when :file
            raise NoPromptDir, spec.id unless prompt_dir

            file = PromptFile.new(path: File.join(prompt_dir, prompt_file_name(spec.id)), contents: turn.prompt)
            build.call(prompt_file: file)
          end
        end

        # The turn's bundle lowered for this backend.
        # @api private
        def lower_tools(spec, turn)
          Mcp.lower(turn.tools, spec.mcp_injection)
        rescue Mcp::McpError => e
          raise McpRefused.new(spec.id, e)
        end

        # Folds the lowering's environment and files into +inv+. Its
        # arguments went through the +mcp_arg+ placeholder in {.build}, and
        # its protocol fields onto the {ProtocolTurn}. A Claude +.mcp.json+
        # becomes a private +--mcp-config+ file under +:strict_config+.
        # @api private
        def apply_mcp(inv, spec, mcp, claude_mcp, prompt_dir)
          claude_mcp = Wire.enum(claude_mcp, CLAUDE_MCP_MODES, 'claude_mcp')
          inv = inv.with(env: inv.env.merge(mcp.env)) unless mcp.env.empty?
          return inv if mcp.files.empty?
          return inv.with(files: inv.files + mcp.files) unless spec.mcp_injection == :claude_mcp_json &&
                                                               claude_mcp == :strict_config

          dir = prompt_dir || Dir.tmpdir
          contents = JSON.pretty_generate(mcp.files.first.contents)
          file = PromptFile.new(path: File.join(dir, mcp_config_name(spec.id)), contents: "#{contents}\n")
          inv.with(args: inv.args + ['--mcp-config', file.path, '--strict-mcp-config'], mcp_config: file)
        end

        # @api private
        def mcp_config_name(id) = "cosmos-mcp-#{id}-#{Process.pid}-#{SecureRandom.hex(4)}.json"

        # @api private
        def protocol_turn(turn)
          ProtocolTurn.new(prompt: turn.prompt, model: model_of(turn), images: turn.images,
                           resume_session_id: turn.resume_session_id, posture: turn.posture)
        end

        # @api private
        def build(spec, detected, turn, method, prompt_arg: nil, stdin: nil, prompt_file: nil, mcp_args: [],
                  policy_args: [], system_prompt: nil)
          scalars = { 'model' => model_of(turn), 'prompt' => prompt_arg, 'prompt_file' => prompt_file&.path,
                      'resume_id' => turn.resume_session_id, 'session_id' => turn.new_session_id,
                      'cwd' => turn.cwd, 'system_prompt' => system_prompt, 'effort' => turn.effort }
          repeats = { 'dir' => turn.extra_dirs, 'image' => turn.images, 'mcp_arg' => mcp_args,
                      'policy_arg' => policy_args }
          args = spec.args.select { |rule| holds?(spec, rule, detected, turn) }.flat_map do |rule|
            render(rule, scalars, repeats)
          end
          Invocation.new(backend: spec.id, program: detected.path, args: args, cwd: turn.cwd, env: spec.env,
                         prompt_method: method, stdin: stdin, prompt_file: prompt_file, resuming: turn.resuming?)
        end

        # @api private
        def holds?(spec, rule, detected, turn)
          rule.when.all? do |c|
            case c.type
            when :capability then detected.has?(c.name)
            when :not_capability then !detected.has?(c.name)
            when :unattended then turn.posture == :unattended
            when :supervised then turn.posture == :supervised
            when :resuming then turn.resuming?
            when :fresh then !turn.resuming?
            when :steering then steering_of(spec, turn).type != :none
            when :isolated then turn.isolated
            when :no_tool_bundle then turn.tools.empty?
            end
          end
        end

        # The input channel a turn gets: the spec's, when the turn asks for
        # one.
        #
        # @return [Steering]
        def steering_of(spec, turn) = turn.steer ? spec.steering : Steering.new

        # @api private
        def render(rule, scalars, repeats)
          names = rule.placeholders
          return [] if names.reject { |n| REPEATING.include?(n) }.any? { |n| scalars[n].nil? }

          repeat = REPEATING.find { |r| names.include?(r) }
          return rule.args.map { |a| substitute(a) { |n| scalars[n] } } unless repeat

          repeats.fetch(repeat).flat_map do |value|
            rule.args.map { |a| substitute(a) { |n| REPEATING.include?(n) ? value : scalars[n] } }
          end
        end

        # One left-to-right pass: replaced text is never rescanned, and an
        # unknown placeholder is kept as it is.
        #
        # @param arg [String]
        # @yieldparam name [String]
        # @yieldreturn [String, nil]
        # @return [String]
        def substitute(arg)
          out = +''
          rest = arg
          while (start = rest.index('{'))
            out << rest[0...start]
            after = rest[(start + 1)..]
            close = after.index('}')
            unless close
              out << rest[start..]
              return out
            end
            name = after[0...close]
            value = yield(name)
            out << (value.nil? ? "{#{name}}" : value)
            rest = after[(close + 1)..]
          end
          out << rest
        end

        # @api private
        def model_of(turn)
          m = turn.model
          m.nil? || m.empty? || m == 'default' ? nil : m
        end

        # @api private
        def prompt_file_name(id) = "cosmos-prompt-#{id}-#{Process.pid}-#{SecureRandom.hex(4)}.txt"

        # One line of +--input-format stream-json+: an Anthropic user message.
        #
        # @param prompt [String]
        # @return [String]
        def stream_json_user_message(prompt)
          message = { 'role' => 'user', 'content' => [{ 'type' => 'text', 'text' => prompt }] }
          "#{JSON.generate({ 'type' => 'user', 'message' => message })}\n"
        end

        # The largest prompt put on the command line when the spec gives no
        # +max_arg_bytes+: inside Linux's 128 KiB argument cap and Windows'
        # 32 767-unit command line. {.fits_command_line?} then checks the
        # whole line.
        #
        # @return [Integer]
        def default_max_arg_bytes = Gem.win_platform? ? 30_000 : 100_000

        # Whether +program args+ fits the platform's command-line limits. On
        # Windows the arguments are measured after quoting them the way
        # +CommandLineToArgvW+ (and a +.cmd+ shim, capped at 8 191) needs.
        #
        # @return [Boolean]
        def fits_command_line?(program, args, windows: Gem.win_platform?)
          if windows
            shim = %w[.cmd .bat].include?(File.extname(program.to_s).downcase)
            limit = shim ? 8_191 : 32_767
            len = windows_quoted_len(program.to_s) + args.sum { |a| 1 + windows_quoted_len(a) }
            len < limit
          else
            return false if args.any? { |a| a.bytesize >= MAX_ARG_STRLEN }

            program.to_s.bytesize + 1 + args.sum { |a| a.bytesize + 1 } <= MAX_TOTAL_ARGS
          end
        end

        # Length of +arg+ once quoted for +CommandLineToArgvW+: wrapped in
        # quotes when it has spaces, tabs or quotes, with backslashes before
        # a quote doubled and each quote escaped. Counted in UTF-16 units.
        #
        # @return [Integer]
        def windows_quoted_len(arg)
          return utf16_len(arg) if !arg.empty? && !arg.match?(/[ \t"\n]/)

          len = 2
          backslashes = 0
          arg.each_char do |c|
            case c
            when '\\' then backslashes += 1
            when '"'
              len += (backslashes * 2) + 2
              backslashes = 0
            else
              len += backslashes + utf16_len(c)
              backslashes = 0
            end
          end
          len + (backslashes * 2)
        end

        # @api private
        def utf16_len(str) = str.encode(Encoding::UTF_16LE).bytesize / 2
      end
    end
  end
end
