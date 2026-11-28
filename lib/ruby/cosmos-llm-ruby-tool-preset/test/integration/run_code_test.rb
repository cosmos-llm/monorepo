# frozen_string_literal: true

# Assertion-heavy tests: the method and class size cops are off here.
# rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/ClassLength

require_relative 'sandbox_helper'
require 'cosmos/llm/test_helper'

module PresetIntegration
  # The run_code preset and its package cache, over a fake sandbox (1072).
  class RunCodeTest < Minitest::Test
    include Helpers
    include Cosmos::Llm::TestHelper

    Policy = Preset::SandboxPolicy

    def setup
      @cache_root = Dir.mktmpdir('packages')
      @sandbox = FakeSandbox.new do |argv, _policy, dir|
        if argv.first == 'gem'
          FileUtils.mkdir_p(File.join(dir, 'gems/rainbow-3.1.1'))
          ['installed', '', 0]
        else
          code = File.read(File.join(dir, argv.last))
          File.write(File.join(dir, 'out.csv'), "a,b\n1,2\n") if code.include?('csv')
          File.binwrite(File.join(dir, 'plot.png'), "\x89PNG\r\n\x1A\n\0".b) if code.include?('png')
          ["#{argv.last}: #{code}\n", '', code.include?('fail') ? 1 : 0]
        end
      end
    end

    def teardown
      FileUtils.remove_entry(@cache_root)
      clear_replies
      super
    end

    def tool(**options)
      Preset.run_code(backend: @sandbox, interpreters: { ruby: 'sh', python: 'sh', javascript: 'sh' }, **options)
    end

    def test_the_schema
      spec = tool(languages: %i[ruby python]).spec

      assert_equal %i[language code], spec.parameters.map(&:name)
      assert_equal %w[ruby python], spec.parameters.first.enum
      assert_raises(ArgumentError) { Preset.run_code(languages: %i[cobol]) }
    end

    def test_each_call_gets_a_fresh_directory_holding_only_the_code
      t = tool
      run_tool(t, language: 'python', code: 'print(1)')
      run_tool(t, language: 'ruby', code: 'puts 2')

      assert_equal([['main.py'], ['main.rb']], @sandbox.runs.map { |r| r[:files] })
      dirs = @sandbox.runs.map { |r| r[:dir] }
      assert_equal 2, dirs.uniq.size
      refute(dirs.any? { |d| File.exist?(d) }, 'run directories are removed')
      assert_equal 'main.py', @sandbox.runs.first[:argv].last
      assert File.absolute_path?(@sandbox.runs.first[:argv].first), 'the interpreter is resolved on the host'
    end

    def test_the_result_has_output_and_files
      outcome, body = run_tool(tool, language: 'shell', code: 'write csv')

      refute outcome.is_error
      assert_equal ["main.sh: write csv\n", 'isolated', true], body.values_at('stdout', 'sandbox', 'success')
      assert_equal [{ 'path' => 'out.csv', 'size' => 8, 'content' => "a,b\n1,2\n" }], body['files']
    end

    def test_images_come_back_as_attachments
      outcome = tool.call_outcome(language: 'python', code: 'save png')

      assert_equal 'image/png', outcome.content.last.source.media_type
      body = JSON.parse(outcome.content.first.text)
      assert_equal [{ 'path' => 'plot.png', 'size' => 9, 'attached' => true }], body['files']
    end

    def test_a_failing_program_is_a_result
      outcome, body = run_tool(tool, language: 'ruby', code: 'fail')

      refute outcome.is_error
      assert_equal [false, 1], body.values_at('success', 'exit_code')
    end

    def test_mounts_are_read_only_under_mnt
      run_tool(tool(mounts: { 'data' => @cache_root }), language: 'ruby', code: 'x')

      assert_equal([[@cache_root, '/mnt/data', false]],
                   @sandbox.runs.first[:mounts].map { |m| [m.source, m.target, m.writable] })
    end

    def test_a_missing_interpreter_is_an_error
      t = Preset.run_code(backend: @sandbox, interpreters: { ruby: 'no-such-ruby' })
      _, body = run_tool(t, language: 'ruby', code: 'x')

      assert_includes body['error'], 'not installed'
      assert_empty @sandbox.runs
    end

    def test_packages_are_installed_once_and_mounted_read_only
      cache = Preset::PackageCache.new(backend: @sandbox, root: @cache_root,
                                       install_policy: Policy.new(name: 'install', writable: ['.'], network: :all))
      t = tool(packages: { gems: %w[rainbow] }, package_cache: cache)
      run_tool(t, language: 'ruby', code: 'a')
      run_tool(t, language: 'ruby', code: 'b')

      installs = @sandbox.runs.select { |r| r[:argv].first == 'gem' }
      assert_equal 1, installs.size
      assert_equal %w[gem install --no-document --install-dir /workspace rainbow], installs.first[:argv]
      run = @sandbox.runs.last
      mount = run[:mounts].find { |m| m.target == '/packages/gems' }
      assert_equal [cache.path_for('gems', %w[rainbow]), false], [mount.source, mount.writable]
      assert File.directory?(File.join(mount.source, 'gems/rainbow-3.1.1'))
      assert_equal '/packages/gems', run[:policy].env['GEM_PATH']
    end

    def test_the_default_install_policy_is_refused_by_a_backend_without_an_egress_proxy
      cache = Preset::PackageCache.new(backend: @sandbox, root: @cache_root)
      _, body = run_tool(tool(packages: { gems: %w[rainbow] }, package_cache: cache), language: 'ruby', code: 'a')

      assert_includes body['error'], 'cannot install gems packages'
      assert_empty @sandbox.runs
      assert_equal %w[index.rubygems.org rubygems.org], Preset::PackageCache.install_policy('gems').network.hosts
    end

    def new_chat
      Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'k')
                 .with_tools(tool(escalate_to: [Policy.online]))
    end

    def test_an_escalated_run_asks_and_binds_to_the_code
      stub_replies(tool_call(:run_code, language: 'python', code: 'fetch()', sandbox: 'online', reason: 'download'),
                   'ok')
      chat = new_chat.tap { |c| c.ask('download it') }
      request = chat.pending_approvals.first

      assert_equal %w[python fetch() online], request.preview.values_at('language', 'code', 'sandbox')
      chat.approve(request)
      saved = JSON.parse(chat.to_json)
      saved['messages'][1]['content'].find { |b| b['type'] == 'tool_use' }['input']['code'] = 'steal()'
      Cosmos::Llm::Chat.from_h(saved, api_key: 'k').with_tools(tool(escalate_to: [Policy.online])).complete

      assert_empty @sandbox.runs
    end

    def test_an_approved_escalated_run_runs_once_under_the_wider_policy
      stub_replies(tool_call(:run_code, language: 'python', code: 'fetch()', sandbox: 'online'), 'ok')
      chat = new_chat.tap { |c| c.ask('download it') }
      chat.approve(chat.pending_questions.first)
      chat.complete
      chat.complete

      assert_equal(['online'], @sandbox.runs.map { |r| r[:policy].name })
    end
  end
end
# rubocop:enable Metrics/AbcSize, Metrics/MethodLength, Metrics/ClassLength
