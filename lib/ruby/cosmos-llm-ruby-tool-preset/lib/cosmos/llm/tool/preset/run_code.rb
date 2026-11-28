# frozen_string_literal: true

require 'cosmos/llm/tool'
require 'json'
require 'tmpdir'
require_relative 'sandbox_policy'
require_relative 'sandbox'
require_relative 'escalation'
require_relative 'exec'
require_relative 'package_cache'

module Cosmos
  module Llm
    module Tool
      # Pre-defined tools (see +cosmos/llm/tool/preset.rb+).
      module Preset
        # The +run_code+ tool: one +run_code(language, code)+ call per
        # snippet, in a sandbox (ruby_llm's +with_code_execution+).
        #
        # - Each call gets a fresh run directory (+/workspace+ inside), which
        #   holds the code as +main.<ext>+ and is removed afterwards.
        # - +mounts+ (+{ "data" => "/host/path" }+) appear read-only at
        #   +/mnt/<name>+.
        # - Files the code writes come back: images and PDFs as attachments,
        #   small text files inline, others by name and size.
        # - stdout and stderr are each kept head and tail (20,000 characters).
        # - +packages+ (+gems:+, +python:+, +npm:+) are installed once per set
        #   by a {PackageCache} and mounted read-only at +/packages/<kind>+,
        #   with +GEM_PATH+, +PYTHONPATH+ and +NODE_PATH+ set.
        # - +escalate_to:+ works as for +exec+ (see {Escalation}).
        #
        # The interpreter is looked up on the host's +PATH+ and run by its
        # absolute path, so it must live under one of the sandbox's
        # read-only system directories ({Sandbox::SYSTEM_PATHS}).
        #
        # @example
        #   tool = Preset.run_code(languages: %i[ruby python])
        #   tool.call(language: 'python', code: 'print(6 * 7)')[:stdout] # => "42\n"
        #
        # @param languages [Array<Symbol>] from {RunCode::LANGUAGES}
        # @param sandbox [SandboxPolicy]
        # @param escalate_to [Array<SandboxPolicy>]
        # @param backend [#run, #supported?]
        # @param mounts [Hash{String=>String}] name => host path
        # @param packages [Hash{Symbol=>Array<String>}] +gems:+, +python:+, +npm:+
        # @param package_cache [PackageCache, nil] defaults to one over +backend+
        # @param interpreters [Hash{Symbol=>String}] overrides of {RunCode::INTERPRETERS}
        # @param verify [Boolean] raise now when the backend or a policy is unsupported
        # @return [Cosmos::Llm::Tool::Definition]
        def self.run_code(languages: %i[ruby python shell], sandbox: SandboxPolicy.isolated, escalate_to: [], # rubocop:disable Metrics/ParameterLists
                          backend: Sandbox.default, mounts: {}, packages: {}, package_cache: nil, interpreters: {},
                          verify: false)
          Sandbox.verify!(backend, sandbox, *escalate_to) if verify
          cache = packages.empty? ? nil : (package_cache || PackageCache.new(backend: backend))
          escalation = Escalation.new(sandbox, escalate_to)
          RunCode.new(languages, backend: backend, escalation: escalation, mounts: mounts, packages: packages,
                                 cache: cache, interpreters: interpreters).definition
        end

        # The +run_code+ tool's definition and handler.
        #
        # @api private
        class RunCode
          # Language => file extension.
          LANGUAGES = { 'ruby' => 'rb', 'python' => 'py', 'shell' => 'sh', 'javascript' => 'js' }.freeze
          # Language => interpreter, looked up on the host's +PATH+.
          INTERPRETERS = { 'ruby' => 'ruby', 'python' => 'python3', 'shell' => 'sh', 'javascript' => 'node' }.freeze
          # Output files up to this size come back inline when they are text.
          INLINE_FILE_CHARS = 20_000
          # The most output files one call reports.
          MAX_FILES = 50

          def initialize(languages, backend:, escalation:, mounts:, packages:, cache:, interpreters:) # rubocop:disable Metrics/ParameterLists
            @languages = RunCode.check_languages(languages)
            @backend = backend
            @escalation = escalation
            @mounts = mounts.map do |name, path|
              Sandbox::Mount.new(source: File.expand_path(path.to_s), target: "/mnt/#{name}")
            end
            @packages = packages
            @cache = cache
            @interpreters = INTERPRETERS.merge(interpreters.transform_keys(&:to_s))
          end

          # @api private
          def self.check_languages(languages)
            languages = languages.map(&:to_s)
            unknown = languages - LANGUAGES.keys
            raise ArgumentError, "unknown language #{unknown.join(', ')}; known: #{LANGUAGES.keys.join(', ')}" if
              unknown.any?

            languages
          end

          # @api private
          def self.preview_fields(input)
            { 'language' => (input['language'] || input[:language]).to_s,
              'code' => (input['code'] || input[:code]).to_s }
          end

          # @return [Cosmos::Llm::Tool::Definition]
          def definition
            tool = Cosmos::Llm::Tool.define(:run_code, register: false)
            tool.description "Run a #{@languages.join(', ')} program in a sandbox with a fresh directory. " \
                             'Files it writes in the current directory come back with the output.'
            tool.parameter :language, type: :string, enum: @languages, required: true, description: 'The language'
            tool.parameter :code, type: :string, required: true, description: 'The whole program'
            @escalation.declare(tool) { |input| RunCode.preview_fields(input) }
            handler = self
            tool.execute { |params| handler.call(params) }
            tool
          end

          # @param params [Hash]
          # @return [Hash, Outcome]
          def call(params)
            language = params[:language].to_s
            policy = @escalation.policy_for(params)
            interpreter = Sandbox.which(@interpreters.fetch(language))
            return { success: false, error: "#{@interpreters[language]} is not installed" } unless interpreter

            run(language, params[:code].to_s, policy, interpreter)
          rescue Escalation::UnknownSandbox, PackageCache::InstallError => e
            { success: false, error: e.message }
          rescue Sandbox::Unsupported => e
            { success: false, error: "#{e.message}. Nothing was run.", sandbox: policy&.name }
          end

          private

          def run(language, code, policy, interpreter)
            Dir.mktmpdir('cosmos-llm-run-') do |dir|
              main = "main.#{LANGUAGES.fetch(language)}"
              File.write(File.join(dir, main), code)
              package_mounts, env = packages
              result = @backend.run([interpreter, main], policy: policy.with(env: env.merge(policy.env)), dir: dir,
                                                         mounts: @mounts + package_mounts,
                                                         on_line: Sandbox.progress_lines)
              respond(language, policy, result, output_files(dir, main))
            end
          end

          def packages
            return [[], {}] unless @cache

            dirs = @cache.ensure_all(@packages)
            [dirs.map { |kind, path| Sandbox::Mount.new(source: path, target: "/packages/#{kind}") },
             PackageCache.environment(dirs.keys)]
          end

          # +[name, size, bytes]+ of each regular file the run left, but the code.
          def output_files(dir, main)
            names = Dir.glob('**/*', base: dir).sort - [main]
            names.filter_map do |rel|
              stat = File.lstat(File.join(dir, rel))
              next unless stat.file?

              [rel, stat.size, stat.size <= Attachments::MAX_BYTES ? File.binread(File.join(dir, rel)) : nil]
            end.first(MAX_FILES)
          end

          def respond(language, policy, result, files)
            hash = { success: result.success?, language: language, sandbox: policy.name }
                   .merge(RunChanges.output(result))
                   .merge(files: files.map { |name, size, bytes| file_entry(name, size, bytes) })
            if Sandbox.network_blocked?(policy, result)
              hash.merge!(network_blocked: true, note: "Sandbox #{policy.name} has no network.")
            end
            Attachments.result(hash, Attachments.blocks(files.map { |name, _, bytes| [name, bytes] }))
          end

          def file_entry(name, size, bytes)
            entry = { path: name, size: size }
            if Attachments.type?(name)
              entry[:attached] = !bytes.nil?
            elsif RunChanges.text?(bytes) && bytes.length <= INLINE_FILE_CHARS
              entry[:content] = bytes.dup.force_encoding(Encoding::UTF_8)
            end
            entry
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
