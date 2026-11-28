# frozen_string_literal: true

require 'json'
require 'securerandom'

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
      # {Runner.run} sets it when given a {SteerHandle}.
      #
      # @example
      #   Cosmos::Llm::Backend::Turn.new(prompt: 'fix the failing test', cwd: '/tmp/repo', model: 'sonnet')
      Turn = Data.define(:prompt, :cwd, :model, :images, :extra_dirs, :resume_session_id, :new_session_id,
                         :uses_tools, :posture, :steer) do
        def initialize(prompt:, cwd:, model: nil, images: [], extra_dirs: [], resume_session_id: nil,
                       new_session_id: nil, uses_tools: true, posture: :supervised, steer: false)
          super(prompt: prompt.to_s, cwd: cwd.to_s, model: model&.to_s, images: images.map(&:to_s).freeze,
                extra_dirs: extra_dirs.map(&:to_s).freeze, resume_session_id: resume_session_id&.to_s,
                new_session_id: new_session_id&.to_s, uses_tools: uses_tools ? true : false,
                posture: Wire.enum(posture, POSTURES, 'posture'), steer: steer ? true : false)
        end

        # @return [Turn]
        def self.from_h(hash)
          h = Wire.hash(hash, 'turn')
          new(prompt: h.fetch('prompt'), cwd: h.fetch('cwd'), model: h['model'], images: h['images'] || [],
              extra_dirs: h['extra_dirs'] || [], resume_session_id: h['resume_session_id'],
              new_session_id: h['new_session_id'], uses_tools: h.fetch('uses_tools', true),
              posture: h['posture'] || :supervised, steer: h['steer'])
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
      # rather than on the command line: for the ACP client ({Acp}) here,
      # and the drivers of -1129, which this gem does not have yet.
      #
      # +fallback_prompt+ is sent instead of +prompt+ when the session to
      # resume cannot be loaded and a new one is made: the prompt with the
      # full transcript ({Resume.run}, -1130).
      ProtocolTurn = Data.define(:prompt, :model, :images, :resume_session_id, :posture, :fallback_prompt) do
        def initialize(prompt:, model: nil, images: [], resume_session_id: nil, posture: :supervised,
                       fallback_prompt: nil)
          super
        end

        # @return [ProtocolTurn]
        def self.from_h(hash)
          h = Wire.hash(hash, 'protocol')
          new(prompt: h.fetch('prompt'), model: h['model'], images: h['images'] || [],
              resume_session_id: h['resume_session_id'], posture: (h['posture'] || :supervised).to_sym,
              fallback_prompt: h['fallback_prompt'])
        end

        # @return [Hash]
        def to_h
          hash = { 'prompt' => prompt }
          hash['model'] = model if model
          hash['images'] = images unless images.empty?
          hash['resume_session_id'] = resume_session_id if resume_session_id
          hash['posture'] = posture.to_s
          hash['fallback_prompt'] = fallback_prompt if fallback_prompt
          hash
        end
      end

      # A command ready to spawn. Mirrors the Rust +Invocation+; {#to_h} is
      # its serde shape (+tests/golden/invocation.json+). With no +stdin+
      # payload, stdin is closed at once. +steering+ is the input channel
      # kept open for steering: with +stdin_jsonl+ stdin stays open after
      # the prompt line.
      Invocation = Data.define(:backend, :program, :args, :cwd, :env, :prompt_method, :stdin, :prompt_file,
                               :protocol, :resuming, :steering) do
        def initialize(backend:, program:, args:, cwd:, prompt_method:, env: {}, stdin: nil, prompt_file: nil,
                       protocol: nil, resuming: false, steering: Steering.new)
          super(backend: backend.to_s, program: program.to_s, args: args.map(&:to_s).freeze, cwd: cwd.to_s,
                env: env.to_h { |k, v| [k.to_s, v.to_s] }.freeze,
                prompt_method: Wire.enum(prompt_method, PROMPT_METHODS, 'prompt method'), stdin: stdin,
                prompt_file: prompt_file, protocol: protocol, resuming: resuming ? true : false,
                steering: steering.is_a?(Steering) ? steering : Steering.from_h(steering))
        end

        # @return [Invocation]
        def self.from_h(hash)
          h = Wire.hash(hash, 'invocation')
          new(backend: h.fetch('backend'), program: h.fetch('program'), args: h.fetch('args'), cwd: h.fetch('cwd'),
              env: h['env'] || {}, prompt_method: h.fetch('prompt_method'), stdin: h['stdin'],
              prompt_file: h['prompt_file'] && PromptFile.from_h(h['prompt_file']),
              protocol: h['protocol'] && ProtocolTurn.from_h(h['protocol']), resuming: h['resuming'],
              steering: h['steering'])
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

        module_function

        # Checks the posture rules without building anything.
        #
        # @param spec [BackendSpec]
        # @param turn [Turn]
        # @return [nil]
        # @raise [PostureRefused]
        def check_posture(spec, turn)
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
        # @param prompt_dir [String, nil] where prompt files go; required for +:file+
        # @return [Invocation]
        # @raise [LaunchError]
        # @example
        #   reg = Cosmos::Llm::Backend::Registry.builtin
        #   found = Cosmos::Llm::Backend::Detected.assume('claude', '/usr/bin/claude')
        #   turn = Cosmos::Llm::Backend::Turn.new(prompt: 'hello', cwd: '/tmp', posture: :unattended)
        #   Cosmos::Llm::Backend::Planner.plan(reg['claude'], found, turn).stdin # => "hello"
        def plan(spec, detected, turn, prompt_dir: nil)
          raise BackendUnavailable, spec.id unless detected.available && detected.path

          check_posture(spec, turn)
          protocol = spec.prompt_delivery.prompt_methods.include?(:protocol)
          if !turn.images.empty? && !protocol && spec.args.none? { |r| r.placeholders.include?('image') }
            raise ImagesUnsupported, spec.id
          end

          max_arg = spec.prompt_delivery.max_arg_bytes || default_max_arg_bytes
          steering = steering_of(spec, turn)
          # Steering by stdin sends the prompt the same way, as the first line.
          methods = steering.type == :stdin_jsonl ? [:stdin] : spec.prompt_delivery.prompt_methods
          methods.each do |method|
            inv = attempt(spec, detected, turn, method, max_arg, prompt_dir)
            return inv.with(steering: steering) if inv
          end
          raise PromptTooLarge.new(spec.id, turn.prompt.bytesize)
        end

        # The invocation for one delivery method, or nil when the prompt does
        # not fit it.
        # @api private
        def attempt(spec, detected, turn, method, max_arg, prompt_dir)
          case method
          when :protocol
            build(spec, detected, turn, method).with(protocol: protocol_turn(turn))
          when :stdin
            stream_json = spec.prompt_delivery.stdin_format == :stream_json ||
                          steering_of(spec, turn).type == :stdin_jsonl
            payload = stream_json ? stream_json_user_message(turn.prompt) : turn.prompt
            build(spec, detected, turn, method, stdin: payload)
          when :arg
            return nil if turn.prompt.bytesize > max_arg

            inv = build(spec, detected, turn, method, prompt_arg: turn.prompt)
            fits_command_line?(inv.program, inv.args) ? inv : nil
          when :file
            raise NoPromptDir, spec.id unless prompt_dir

            file = PromptFile.new(path: File.join(prompt_dir, prompt_file_name(spec.id)), contents: turn.prompt)
            build(spec, detected, turn, method, prompt_file: file)
          end
        end

        # @api private
        def protocol_turn(turn)
          ProtocolTurn.new(prompt: turn.prompt, model: model_of(turn), images: turn.images,
                           resume_session_id: turn.resume_session_id, posture: turn.posture)
        end

        # @api private
        def build(spec, detected, turn, method, prompt_arg: nil, stdin: nil, prompt_file: nil)
          scalars = { 'model' => model_of(turn), 'prompt' => prompt_arg, 'prompt_file' => prompt_file&.path,
                      'resume_id' => turn.resume_session_id, 'session_id' => turn.new_session_id,
                      'cwd' => turn.cwd }
          repeats = { 'dir' => turn.extra_dirs, 'image' => turn.images, 'mcp_arg' => [] }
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
