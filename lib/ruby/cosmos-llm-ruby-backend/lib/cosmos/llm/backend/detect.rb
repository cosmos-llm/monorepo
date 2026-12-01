# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # The value passed to a +:reject_check+ probe. No option can accept
      # it, so the CLI fails before it does any work.
      REJECT_PROBE_VALUE = '__cosmos_capability_probe__'

      # Output fragments (lower-cased) that mean the CLI does not know an
      # option: commander, yargs and clap wordings.
      UNKNOWN_OPTION_MARKERS = ['unknown option', 'unknown argument', 'unexpected argument',
                                'unrecognized option'].freeze

      # Whether a backend is logged in.
      AUTH_STATUSES = %i[ok missing unknown].freeze

      # Where a model list came from: the spec's fixed list, the CLI's own
      # list, or the spec's fallback because the list command failed.
      MODELS_SOURCES = %i[static live fallback].freeze

      # The kinds of {Diagnostic}.
      DIAGNOSTIC_CODES = %i[not_found probe_timed_out probe_failed auth_missing models_fallback].freeze

      # One note from detection.
      Diagnostic = Data.define(:code, :message) do
        def initialize(code:, message:)
          super(code: Wire.enum(code, DIAGNOSTIC_CODES, 'diagnostic code'), message: message.to_s)
        end

        # @return [Diagnostic]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'diagnostic')
          new(code: hash.fetch('code'), message: hash.fetch('message'))
        end

        # @return [Hash]
        def to_h = { 'code' => code.to_s, 'message' => message }
      end

      # What detection found for one spec. Mirrors the Rust +Detected+;
      # {#to_h} is its serde shape (+tests/golden/detected.json+).
      #
      # +capabilities+ holds each probed capability, on or off; a probe that
      # could not decide leaves its capability off.
      #
      # +verified_policies+ holds the digests of the tool policies a canary
      # showed to hold on this executable ({Verify}); {Planner.plan} refuses
      # any other policy.
      Detected = Data.define(:id, :available, :path, :version, :auth, :capabilities, :models, :models_source,
                             :diagnostics, :verified_policies) do
        def initialize(id:, available: false, path: nil, version: nil, auth: :unknown, capabilities: {},
                       models: [], models_source: :static, diagnostics: [], verified_policies: [])
          super(id: id.to_s, available: available ? true : false, path: path&.to_s, version: version&.to_s,
                auth: Wire.enum(auth, AUTH_STATUSES, 'auth status'),
                capabilities: capabilities.to_h { |k, v| [k.to_s, v ? true : false] }.freeze,
                models: models.map { |m| m.is_a?(ModelOption) ? m : ModelOption.from_h(m) }.freeze,
                models_source: Wire.enum(models_source, MODELS_SOURCES, 'models source'),
                diagnostics: diagnostics.map { |d| d.is_a?(Diagnostic) ? d : Diagnostic.from_h(d) }.freeze,
                verified_policies: verified_policies.map(&:to_s).freeze)
        end

        # A result for a spec that was not probed: unavailable, nothing known.
        #
        # @return [Detected]
        def self.unavailable(id) = new(id: id)

        # A result for an executable at +path+ assumed to work, with no
        # capabilities: for callers that skip detection.
        #
        # @return [Detected]
        def self.assume(id, path) = new(id: id, available: true, path: path)

        # @return [Detected]
        def self.from_h(hash)
          h = Wire.hash(hash, 'detected')
          new(id: h.fetch('id'), available: h['available'], path: h['path'], version: h['version'],
              auth: h['auth'] || :unknown, capabilities: h['capabilities'] || {}, models: h['models'] || [],
              models_source: h['models_source'] || :static, diagnostics: h['diagnostics'] || [],
              verified_policies: h['verified_policies'] || [])
        end

        # Whether the capability was detected.
        def has?(capability) = capabilities.fetch(capability.to_s, false)

        # A copy with a capability set, for callers that know better than
        # the probe.
        #
        # @return [Detected]
        def with_capability(capability, enabled) = with(capabilities: capabilities.merge(capability.to_s => enabled))

        # Whether a canary passed for the policy with this
        # {ToolPolicy#digest}.
        def policy_verified?(digest) = verified_policies.include?(digest)

        # A copy recording that a canary passed for +policy+, for callers
        # that ran one themselves or keep results across processes.
        #
        # @param policy [ToolPolicy]
        # @return [Detected]
        def with_verified_policy(policy)
          digest = policy.digest
          policy_verified?(digest) ? self : with(verified_policies: verified_policies + [digest])
        end

        # A copy recording a passed check that ran against this executable
        # as it is now. A check that failed, was for another backend, or ran
        # against a different build is ignored.
        #
        # @param check [PolicyCheck]
        # @return [Detected]
        def with_check(check)
          current = path && Fingerprint.of(path)
          same = !check.executable.nil? && check.executable == current
          return self unless check.passed? && check.backend == id && same && !policy_verified?(check.policy)

          with(verified_policies: verified_policies + [check.policy])
        end

        # @return [Hash] the serde shape
        def to_h
          hash = { 'id' => id, 'available' => available }
          hash['path'] = path if path
          hash['version'] = version if version
          hash['auth'] = auth.to_s
          hash['capabilities'] = capabilities.sort.to_h unless capabilities.empty?
          hash['models'] = models.map(&:to_h) unless models.empty?
          hash['models_source'] = models_source.to_s
          hash['diagnostics'] = diagnostics.map(&:to_h) unless diagnostics.empty?
          hash['verified_policies'] = verified_policies unless verified_policies.empty?
          hash
        end
      end

      # Probes backends and caches the results. Mirrors the Rust +Detector+.
      #
      # {#detect} probes every spec in parallel, one thread each. Each probe
      # has its own timeout and each backend is isolated, so a CLI that hangs
      # or crashes is reported as unavailable while the others are still
      # returned. Detection probes the exact executable a run will spawn
      # ({Detected#path}).
      #
      # Results are cached by spec, executable path, size and modification
      # time, so reinstalling a CLI invalidates its entry. A result with a
      # timed-out probe is not cached: it may have been a slow first start.
      # Tool-policy canary results ({#verify_policy}) are cached the same
      # way, and each passed one is added to the {Detected} returned for the
      # same executable.
      #
      # @example
      #   detector = Cosmos::Llm::Backend::Detector.new(probe_timeout: 2)
      #   detector.detect(Cosmos::Llm::Backend::Registry.builtin.specs).select(&:available)
      class Detector
        # @return [Float] timeout for each version, auth, help and capability probe
        attr_reader :probe_timeout
        # @return [Float] timeout for the model-list command, which may call the network
        attr_reader :models_timeout
        # @return [String, nil] directories to search instead of +PATH+
        attr_reader :search_path
        # @return [Hash{String => String}] extra environment for probes
        attr_reader :env

        def initialize(probe_timeout: 5, models_timeout: 15, search_path: nil, env: {})
          @probe_timeout = probe_timeout
          @models_timeout = models_timeout
          @search_path = search_path
          @env = env.to_h { |k, v| [k.to_s, v.to_s] }
          @cache = {}
          @checks = {}
          @lock = Mutex.new
        end

        # Probes every spec in parallel.
        #
        # @param specs [Array<BackendSpec>]
        # @return [Array<Detected>] one per spec, in the same order
        def detect(specs)
          specs.map { |spec| Thread.new { detect_one(spec) } }.map(&:value)
        end

        # Probes one spec, or returns its cached result.
        #
        # @param spec [BackendSpec]
        # @return [Detected]
        def detect_one(spec)
          path = Detector.resolve(spec, search_path)
          unless path
            return Detected.new(id: spec.id, diagnostics: [Diagnostic.new(code: :not_found,
                                                                          message: "none of #{spec.bins} found")])
          end

          key = cache_key(spec, path)
          hit = key && @lock.synchronize { @cache[key] }
          return with_passed_checks(key, hit) if hit

          detected = SpecProbe.new(spec, path, self).run
          timed_out = detected.diagnostics.any? { |d| d.code == :probe_timed_out }
          @lock.synchronize { @cache[key] = detected } if key && !timed_out
          key ? with_passed_checks(key, detected) : detected
        end

        # Forgets every cached result, canary checks included.
        def clear
          @lock.synchronize do
            @cache.clear
            @checks.clear
          end
        end

        # The key detection and canary results are cached under: the spec,
        # the executable's path, size and modification time.
        #
        # @return [Array, nil] nil when the executable cannot be read
        # @api private
        def cache_key(spec, path)
          stat = File.stat(path)
          [JSON.generate(spec.to_h), path, stat.size, stat.mtime.to_r]
        rescue SystemCallError
          nil
        end

        # @return [PolicyCheck, nil]
        # @api private
        def cached_check(key, digest) = @lock.synchronize { @checks[[key, digest]] }

        # @api private
        def store_check(key, digest, check) = @lock.synchronize { @checks[[key, digest]] = check }

        # Finds the first of a spec's +bins+ that exists, searching
        # +search_path+ (or +PATH+). A name with a path separator is used as
        # a path.
        #
        # @param spec [BackendSpec]
        # @param search_path [String, nil]
        # @return [String, nil]
        def self.resolve(spec, search_path = nil)
          dirs = (search_path || ENV.fetch('PATH', '')).split(File::PATH_SEPARATOR).reject(&:empty?)
          spec.bins.reject { |b| b.strip.empty? }.each do |bin|
            found = resolve_bin(bin, dirs)
            return found if found
          end
          nil
        end

        # @api private
        def self.resolve_bin(bin, dirs)
          separators = [File::SEPARATOR, File::ALT_SEPARATOR].compact
          return executable?(bin) ? bin : nil if separators.any? { |sep| bin.include?(sep) }

          dirs.each do |dir|
            executable_names(bin).each do |name|
              full = File.join(dir, name)
              return full if executable?(full)
            end
          end
          nil
        end

        # @api private
        def self.executable_names(bin)
          return [bin] unless Gem.win_platform?

          exts = ENV.fetch('PATHEXT', '.EXE;.CMD;.BAT;.COM').split(';').reject(&:empty?)
          [bin] + exts.map { |e| "#{bin}#{e.downcase}" }
        end

        # @api private
        def self.executable?(path) = File.file?(path) && File.executable?(path)

        # Reads a model list printed by a CLI.
        #
        # @param text [String]
        # @param format [Symbol] +:lines+ or +:json+
        # @return [Array<ModelOption>]
        # @example
        #   Detector.parse_models("anthropic/sonnet  (default)\nopenai/gpt-5\n", :lines).first.id
        #   # => "anthropic/sonnet"
        def self.parse_models(text, format)
          out = []
          push = ->(m) { out << m if !m.id.empty? && out.none? { |o| o.id == m.id } }
          case format.to_sym
          when :lines
            text.each_line { |line| (id = line.split.first) && push.call(ModelOption.new(id: id)) }
          when :json
            json_models(text).each { |m| push.call(m) }
          end
          out
        end

        # @api private
        def self.json_models(text)
          value = JSON.parse(text)
          list = value.is_a?(Array) ? value : (value.is_a?(Hash) && value['models'].is_a?(Array) && value['models'])
          json_model_options(Array(list))
        rescue JSON::ParserError
          []
        end

        # @api private
        def self.json_model_options(list)
          list.filter_map do |item|
            next ModelOption.new(id: item) if item.is_a?(String)
            next unless item.is_a?(Hash)
            next if item['visibility'] == 'hidden'

            id = %w[slug id].map { |k| item[k] }.find { |v| v.is_a?(String) }
            next unless id

            label = %w[display_name name].map { |k| item[k] }.find { |v| v.is_a?(String) }
            ModelOption.new(id: id, label: label == id ? nil : label)
          end
        end

        private

        # +detected+ with every policy that passed its canary on this
        # executable.
        def with_passed_checks(key, detected)
          passed = @lock.synchronize do
            @checks.filter_map { |(k, digest), check| digest if k == key && check.passed? }
          end
          detected.with(verified_policies: (detected.verified_policies | passed).sort)
        end
      end

      # Probing one spec: version first, then auth, help, reject checks and
      # models, in parallel.
      # @api private
      class SpecProbe
        def initialize(spec, path, detector)
          @spec = spec
          @path = path
          @detector = detector
          @env = spec.env.merge(detector.env)
          @notes = []
        end

        def run
          version = probe(@spec.version_args)
          return failed(version) unless version.success?

          threads = { auth: Thread.new { auth }, help: Thread.new { help }, rejects: Thread.new { rejects },
                      models: Thread.new { models } }
          results = threads.transform_values(&:value)
          build(version, results)
        end

        private

        def build(version, results)
          auth, auth_notes = results[:auth]
          capabilities = {}
          (results[:help] + results[:rejects]).each do |cap, on, notes|
            capabilities[cap] = on
            auth_notes += notes
          end
          models, source, model_notes = results[:models]
          text = version.stdout.strip.empty? ? version.output : version.stdout
          Detected.new(id: @spec.id, available: true, path: @path, version: first_line(text), auth: auth,
                       capabilities: capabilities, models: models, models_source: source,
                       diagnostics: auth_notes + model_notes)
        end

        def probe(args, timeout: @detector.probe_timeout)
          Probe.run(@path, args, env: @env, timeout: timeout)
        end

        def note(code, message) = Diagnostic.new(code: code, message: message)

        def failed(result)
          message = case result.status
                    when :timed_out then return unavailable(note(:probe_timed_out, 'version probe timed out'))
                    when :spawn_failed then "version probe could not start: #{result.error}"
                    else "version probe exited with #{result.code || 'a signal'}: #{first_line(result.output) || ''}"
                    end
          unavailable(note(:probe_failed, message))
        end

        def unavailable(diagnostic)
          Detected.new(id: @spec.id, path: @path, diagnostics: [diagnostic])
        end

        def first_line(text) = text.each_line.map(&:strip).find { |l| !l.empty? }

        def auth
          return [:unknown, []] unless @spec.auth_probe

          result = probe(@spec.auth_probe.args)
          status = Detection.classify_auth(result, @spec.auth_probe.missing_patterns)
          notes = if result.status == :timed_out
                    [note(:probe_timed_out, 'auth probe timed out')]
                  elsif status == :missing
                    [note(:auth_missing, "not logged in: #{first_line(result.output) || ''}")]
                  else
                    []
                  end
          [status, notes]
        end

        def help
          wanted = @spec.capabilities_probe.select { |p| p.probe_method == :help }
          return [] if wanted.empty?

          # Help output is read whatever the exit code: some CLIs exit 1
          # after printing it.
          result = probe(@spec.help_args)
          text = result.exited? ? result.output : ''
          out = wanted.map { |p| [p.capability, text.include?(p.flag), []] }
          case result.status
          when :timed_out then out.first[2] << note(:probe_timed_out, 'help probe timed out')
          when :spawn_failed then out.first[2] << note(:probe_failed, "help probe could not start: #{result.error}")
          end
          out
        end

        def rejects
          checks = @spec.capabilities_probe.select { |p| p.probe_method == :reject_check }
          threads = checks.map do |p|
            Thread.new do
              result = probe(@spec.probe_args_prefix + [p.flag, REJECT_PROBE_VALUE])
              notes = result.status == :timed_out ? [note(:probe_timed_out, "#{p.flag} probe timed out")] : []
              [p.capability, Detection.accepts_flag?(result, p.flag), notes]
            end
          end
          threads.map(&:value)
        end

        def models
          source = @spec.models
          return [source.models, :static, []] if source.type == :static

          result = probe(source.args, timeout: @detector.models_timeout)
          if result.success?
            list = Detector.parse_models(result.stdout, source.format)
            return [list, :live, []] unless list.empty?
          end
          why = case result.status
                when :timed_out then 'timed out'
                when :spawn_failed then "could not start: #{result.error}"
                else result.code&.zero? ? 'printed no models' : "exited with #{result.code.inspect}"
                end
          [source.fallback, :fallback, [note(:models_fallback, "model list #{why}")]]
        end
      end

      # The pure decisions detection makes from a probe's result.
      module Detection
        module_function

        # Exit 0 without a "missing" pattern is logged in; a non-zero exit
        # or a pattern is not; anything else is unknown.
        #
        # @param result [Probe::Result]
        # @param missing [Array<String>]
        # @return [Symbol] +:ok+, +:missing+ or +:unknown+
        def classify_auth(result, missing)
          return :unknown unless result.exited?

          lower = result.output.downcase
          return :missing if missing.any? { |p| lower.include?(p.downcase) }
          return :ok if result.code&.zero?

          result.code ? :missing : :unknown
        end

        # Support needs positive evidence: a non-zero exit whose output names
        # the flag and is not an unknown-option complaint. A clean exit means
        # the CLI ignored the probe value, which proves nothing.
        #
        # @param result [Probe::Result]
        # @param flag [String]
        # @return [Boolean]
        def accepts_flag?(result, flag)
          return false unless result.exited? && result.code != 0

          lower = result.output.downcase
          result.output.include?(flag) && UNKNOWN_OPTION_MARKERS.none? { |m| lower.include?(m) }
        end
      end
    end
  end
end
