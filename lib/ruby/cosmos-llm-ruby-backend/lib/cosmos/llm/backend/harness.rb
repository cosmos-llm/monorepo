# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # The kinds of {HarnessError}, as in the Rust +HarnessErrorKind+:
      #
      # - +:not_installed+: the CLI is not installed or not on +PATH+;
      # - +:not_logged_in+: the CLI is not logged in;
      # - +:usage_limit+: a usage limit, quota or credit balance ran out;
      # - +:refused+: the turn could not be planned (a policy the CLI cannot
      #   express or that failed its canary, or a CLI that cannot switch off
      #   its tools);
      # - +:crashed+: the CLI failed or exited early;
      # - +:timed_out+: no reply within the timeout;
      # - +:no_result+: the turn ended without a final reply.
      HARNESS_ERROR_KINDS = %i[not_installed not_logged_in usage_limit refused crashed timed_out no_result].freeze

      # A failed {HarnessModel} call. It answers {#retryable?} and
      # {#retry_after} like the client gem's errors, so
      # +Cosmos::Llm::Predict.retryable?+ reads its classification: not
      # installed, not logged in, a usage limit or a refused launch are
      # permanent; a crash, a timeout or a missing result are transient.
      class HarnessError < StandardError
        # The kinds worth running again.
        RETRYABLE = %i[crashed timed_out no_result].freeze

        # @return [String] the backend's id
        attr_reader :backend
        # @return [Symbol] one of {HARNESS_ERROR_KINDS}
        attr_reader :kind
        # @return [String] what went wrong, with the tail of the CLI's stderr
        #   when there is one
        attr_reader :detail

        def initialize(backend, kind, detail)
          @backend = backend.to_s
          @kind = Wire.enum(kind, HARNESS_ERROR_KINDS, 'harness error kind')
          @detail = detail.to_s
          super("#{@backend}: #{@detail}")
        end

        # Whether the same call could succeed if run again.
        def retryable? = RETRYABLE.include?(kind)

        # No CLI says how long to wait.
        #
        # @return [nil]
        def retry_after = nil
      end

      # Messages to a turn, and a turn's events to a reply, for
      # {HarnessModel}. Mirrors the free functions of the Rust +harness+
      # module.
      module Harness
        # Error-message fragments (lower-cased) that mean a usage limit.
        LIMIT_PATTERNS = ['usage limit', 'rate limit reached', 'quota', 'credit balance', 'limit will reset',
                          'insufficient credits', 'out of credits'].freeze
        # Error-message fragments (lower-cased) that mean a missing login.
        AUTH_PATTERNS = ['not logged in', 'please run /login', 'invalid api key', 'authentication failed',
                         'unauthorized', 'login required'].freeze

        # What a {HarnessModel#completion} returns: the shape predict reads
        # (+text+, +usage+, +finish_reason+). +usage+ is a
        # +Cosmos::Llm::Usage+ with no cost, or nil.
        Completion = Data.define(:text, :usage, :finish_reason) do
          def initialize(text:, usage: nil, finish_reason: nil)
            super
          end
        end

        module_function

        # The kind of an +error+ event's message: usage limits and missing
        # logins are permanent; anything else is assumed to be a crash.
        #
        # @param message [String]
        # @return [Symbol] +:usage_limit+, +:not_logged_in+ or +:crashed+
        def classify_message(message)
          m = message.to_s.downcase
          return :usage_limit if LIMIT_PATTERNS.any? { |p| m.include?(p) }
          return :not_logged_in if AUTH_PATTERNS.any? { |p| m.include?(p) }

          :crashed
        end

        # Messages as a system prompt and one prompt. System messages are
        # joined; a single other message is the prompt as is, and several
        # (predict's correction turn) are rendered as a transcript.
        #
        # @param messages [Array<Hash>] +role+ and +content+, string or symbol
        #   keys
        # @return [Array(String, String)] the system prompt (nil when there
        #   is none) and the prompt
        def render(messages)
          system = []
          convo = []
          messages.each do |m|
            role = (m[:role] || m['role']).to_s
            content = content_text(m[:content] || m['content']).strip
            role == 'system' ? system << content : convo << [role, content]
          end
          prompt = if convo.size == 1
                     convo.first[1]
                   else
                     turns = convo.map { |role, content| "<#{role}>\n#{content}\n</#{role}>\n\n" }.join
                     "#{turns}Reply as the assistant to the last user message."
                   end
          [system.empty? ? nil : system.join("\n\n"), prompt]
        end

        # The text of a message's content: a string, or the text parts of a
        # list.
        # @api private
        def content_text(content)
          return content.to_s unless content.is_a?(Array)

          content.filter_map { |p| p.is_a?(Hash) ? p[:text] || p['text'] : p.to_s }.join
        end

        # The effort a request's +reasoning:+ asks for: a Hash with
        # +effort+, or an object answering +effort+ (+Cosmos::Llm::Reasoning+).
        # @api private
        def effort_of(reasoning)
          effort = if reasoning.is_a?(Hash) then reasoning[:effort] || reasoning['effort']
                   elsif reasoning.respond_to?(:effort) then reasoning.effort
                   end
          effort&.to_s
        end
      end

      # A counting semaphore, for {HarnessModel}'s per-backend limit.
      # @api private
      class Slots
        def initialize(size)
          @free = size
          @lock = Mutex.new
          @cond = ConditionVariable.new
        end

        def hold
          @lock.synchronize do
            @cond.wait(@lock) while @free.zero?
            @free -= 1
          end
          yield
        ensure
          @lock.synchronize do
            @free += 1
            @cond.signal
          end
        end
      end

      # An installed agent CLI used for single model calls (lib/TODO/-1033):
      # signature-driven calls through the CLI the user already has, on its
      # subscription, instead of an HTTP provider. Mirrors the Rust
      # +harness::HarnessModel+.
      #
      # It is a client for +cosmos-llm-predict+: it answers
      # +completion(messages:, model:, ...)+ with an object that has +text+,
      # +usage+ and +finish_reason+, and {#identity} is +backend:<id>+, so a
      # cached reply is never served across backends. This gem does not
      # depend on predict.
      #
      # Each call is a model call, not an agent session:
      #
      # - Isolated by default ({Turn#isolated}): no user settings, global
      #   instructions, hooks or MCP servers where the CLI can drop them, no
      #   saved session, and a fresh empty working directory.
      # - No tools unless a {ToolPolicy} is given. The turn then runs with an
      #   empty policy, so the CLI's built-in tools are switched off; a CLI
      #   that cannot switch them off (Codex) is refused rather than run with
      #   them. The effective policy (the given one, or the empty one) is
      #   checked by its canary ({Verify}) on first use, unless
      #   +trust_policy+.
      # - Messages become one prompt ({Harness.render}). The system message
      #   goes through the CLI's own system-prompt flag where the spec has
      #   one, else at the top. The prompt goes by stdin.
      # - Failures raise {HarnessError}, whose {HarnessError#retryable?}
      #   predict reads.
      # - At most {DEFAULT_CONCURRENCY} calls run at once per backend id,
      #   across models, unless +concurrency:+ gives this model its own
      #   limit: some CLIs serialize on their own lock files.
      #
      # @example
      #   model = Cosmos::Llm::Backend::HarnessModel.builtin('claude')
      #   Cosmos::Llm::Predict.configure { |s| s.client = model }
      #   reply = model.completion(messages: [{ role: 'user', content: 'Capital of France?' }], model: 'sonnet')
      #   reply.text # => "Paris."
      class HarnessModel
        # Turns at once per backend id, unless +concurrency:+ says otherwise.
        DEFAULT_CONCURRENCY = 3
        # How long one call may take, in seconds.
        DEFAULT_TIMEOUT = 20 * 60

        @slots = {}
        @slots_lock = Mutex.new

        class << self
          # The shared {Slots} for a backend id.
          # @api private
          def slots_for(id) = @slots_lock.synchronize { @slots[id] ||= Slots.new(DEFAULT_CONCURRENCY) }

          # A model over the built-in spec with this id.
          #
          # @return [HarnessModel]
          # @raise [HarnessError] when there is no such built-in spec
          def builtin(id, **)
            spec = Registry.builtin[id]
            raise HarnessError.new(id, :not_installed, 'no built-in spec') unless spec

            new(spec, **)
          end
        end

        # @return [BackendSpec]
        attr_reader :spec
        # @return [ToolPolicy, nil]
        attr_reader :policy
        # @return [Detector]
        attr_reader :detector

        # @param spec [BackendSpec]
        # @param policy [ToolPolicy, nil] lets the agent use these tools;
        #   checked by a canary on first use, unless +trust_policy+
        # @param trust_policy [Boolean] apply the policy (or, without one,
        #   the empty policy) without a canary, taking the CLI's word
        # @param timeout [Numeric] seconds one call may take before it is
        #   killed
        # @param isolated [Boolean] whether turns are isolated from the
        #   user's setup
        # @param cwd [String, nil] the working directory. Without one, an
        #   isolated turn gets a fresh empty directory and any other turn the
        #   process's current directory
        # @param concurrency [Integer, nil] turns at once for this model,
        #   instead of the shared per-backend limit
        # @param detector [Detector] detection (and canary results), shareable
        #   with other models
        # @param verify_timeout [Numeric] seconds the canary may take
        # @param verify_model [String, nil] the model the canary runs on
        # @param on_debug [#call, nil] called with a note about request
        #   settings the CLI cannot take, which were dropped rather than sent
        def initialize(spec, policy: nil, trust_policy: false, timeout: DEFAULT_TIMEOUT, isolated: true, cwd: nil,
                       concurrency: nil, detector: Detector.new, verify_timeout: Verify::DEFAULT_TIMEOUT,
                       verify_model: nil, on_debug: nil)
          @spec = spec
          @policy = policy
          @trust_policy = trust_policy
          @timeout = timeout
          @isolated = isolated
          @cwd = cwd&.to_s
          @slots = concurrency ? Slots.new([concurrency, 1].max) : HarnessModel.slots_for(spec.id)
          @detector = detector
          @verify = { timeout: verify_timeout, model: verify_model }
          @on_debug = on_debug
        end

        # The backend's id.
        #
        # @return [String]
        def backend = spec.id

        # +backend:<id>+, so cached replies never cross backends.
        #
        # @return [String]
        def identity = "backend:#{spec.id}"

        # One model call.
        #
        # @param messages [Array<Hash>] +role+ and +content+
        # @param model [String, nil] the CLI's model (+opus+, +gpt-5.5+)
        # @param reasoning [Hash, #effort, nil] a +reasoning.effort+, sent
        #   where the spec has an +{effort}+ rule
        # @param options [Hash] anything else predict sends (+max_tokens+,
        #   +temperature+, +response_format+, ...): not sent, and listed to
        #   +on_debug+
        # @return [Harness::Completion]
        # @raise [HarnessError]
        def completion(messages:, model: nil, reasoning: nil, **options)
          @slots.hold { call(messages, model, reasoning, options) }
        end

        # The turn for one call, before planning. +detected+ decides whether
        # an effort can be sent: some +{effort}+ rule must hold for its
        # capabilities.
        #
        # @param detected [Detected]
        # @return [Turn]
        def turn_for(messages, detected, model: nil, reasoning: nil, **options)
          system, prompt = Harness.render(messages)
          cwd = @cwd || (@isolated ? '' : Dir.pwd)
          dropped = []
          effort = Harness.effort_of(reasoning)
          if effort && !takes_effort?(detected)
            dropped << 'reasoning.effort'
            effort = nil
          end
          dropped.concat(options.compact.keys.map(&:to_s))
          note("#{spec.id}: not sent, the CLI cannot take them: #{dropped.join(', ')}") unless dropped.empty?
          Turn.new(prompt: prompt, cwd: cwd, isolated: @isolated, system_prompt: system, tool_policy: @policy,
                   uses_tools: !@policy.nil?, model: model.to_s.empty? ? nil : model, effort: effort)
        end

        # @return [String]
        def inspect = "#<#{self.class.name} backend=#{spec.id} policy=#{policy&.digest.inspect} timeout=#{@timeout}>"

        private

        def note(message) = @on_debug&.call(message)

        # Whether some +{effort}+ rule can be emitted for this executable:
        # every capability it requires was detected.
        def takes_effort?(detected)
          spec.args.any? do |r|
            r.placeholders.include?('effort') && r.when.all? do |c|
              case c.type
              when :capability then detected.has?(c.name)
              when :not_capability then !detected.has?(c.name)
              else true
              end
            end
          end
        end

        def fail!(kind, detail) = raise(HarnessError.new(spec.id, kind, detail))

        # Planned first, so an inexpressible policy is refused before any
        # tokens go on a canary; the canary is what makes it safe.
        def call(messages, model, reasoning, options)
          detected = detection
          inv = plan(turn_for(messages, detected, model: model, reasoning: reasoning, **options), detected)
          check_policy(detected)
          reply(inv)
        end

        def detection
          detected = detector.detect_one(spec)
          fail!(:not_installed, "`#{spec.display_name}` is not installed or not on PATH") unless detected.available
          fail!(:not_logged_in, "`#{spec.display_name}` is not logged in") if detected.auth == :missing
          detected
        end

        # The canary for the effective policy on first use. "No tools" is a
        # policy too (the empty one), and a renamed flag would hand the call
        # every tool, so it gets the same check.
        def check_policy(detected)
          policy = @policy || ToolPolicy.new
          return if @trust_policy || detected.policy_verified?(policy.digest)

          check = detector.verify_policy(spec, detected, policy, **@verify)
          return if check.passed?

          fail!(:refused, "the tool policy's canary did not pass (#{check.verdict}): #{check.findings.join('; ')}")
        end

        def plan(turn, detected)
          inv = Planner.plan(spec, detected, turn, allow_unverified_policy: true)
          if @policy.nil? && inv.policy.nil?
            fail!(:refused, 'it cannot switch off its built-in tools, and no tool policy was given')
          end
          inv
        rescue LaunchError => e
          fail!(:refused, e.message)
        end

        def reply(inv)
          text = +''
          usage = nil
          error = nil
          sink = lambda do |e|
            case e['type']
            # Only the text after the last tool call is the reply.
            when 'turn_started', 'tool_call_ready', 'tool_in_flight' then text = +''
            when 'text_delta' then text << e['text'].to_s
            when 'usage' then usage = e['total']
            when 'error' then error = e['message'].to_s
            end
          end
          outcome = run(inv, sink)
          fail!(Harness.classify_message(error), error) if error
          fail!(:no_result, 'the turn ended without a result') if outcome.failed || !outcome.completed
          Harness::Completion.new(text: text, usage: usage && usage_of(usage))
        end

        def run(inv, sink)
          outcome = Runner.run_invocation(inv, spec.stream_format, cancel: Deadline.in(@timeout), &sink)
          fail!(:timed_out, "no reply within #{@timeout.to_i}s") if outcome.interrupted
          outcome
        rescue HarnessError
          raise
        rescue StandardError => e
          fail!(:crashed, e.message)
        end

        def usage_of(total)
          Cosmos::Llm::Usage.new(prompt_tokens: total['prompt_tokens'], completion_tokens: total['completion_tokens'])
        end
      end
    end
  end
end
