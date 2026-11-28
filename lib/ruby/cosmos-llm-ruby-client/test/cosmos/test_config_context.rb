# frozen_string_literal: true

require 'test_helper'
require 'logger'
require 'stringio'
require 'tmpdir'
require 'webmock/minitest'
require 'cosmos/llm/test_helper'

module ConfigContextHelpers
  L = Cosmos::Llm
  JSON_HEADERS = { 'Content-Type' => 'application/json' }.freeze
  OPENAI = 'https://api.openai.com/v1/chat/completions'

  def setup
    WebMock.disable_net_connect!
    @saved_config = L.configuration
    L.configuration = L::Configuration.new
  end

  def teardown
    WebMock.reset!
    L.configuration = @saved_config
  end

  def user(text = 'hi') = [L::Message.user(text)]

  def chat_body(text = 'ok') = { model: 'gpt-4o', choices: [{ message: { role: 'assistant', content: text } }] }

  # Answers every OpenAI chat request with the key it was sent.
  def echo_keys
    stub_request(:post, OPENAI).to_return do |request|
      key = request.headers['Authorization'].to_s.delete_prefix('Bearer ')
      { status: 200, headers: JSON_HEADERS, body: chat_body(key).to_json }
    end
  end

  def with_env(vars)
    old = vars.keys.to_h { |k| [k, ENV.fetch(k, nil)] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    old.each { |k, v| ENV[k] = v }
  end
end

# Contexts: isolation of keys and settings between tenants.
class TestConfigContext < Minitest::Test
  include ConfigContextHelpers

  def test_two_contexts_on_parallel_threads_each_send_their_own_key
    echo_keys
    tenants = %w[key-a key-b].to_h { |key| [key, L.context(name: key) { |c| c.openai.api_key = key }] }

    sent = tenants.flat_map do |key, ctx|
      Array.new(4) do
        Thread.new { [key, ctx.client(:openai, model: 'gpt-4o').reply(messages: user).text] }
      end
    end.map(&:value)

    sent.each { |expected, got| assert_equal expected, got }
  end

  def test_a_client_keeps_its_context_outside_use
    echo_keys
    ctx = L.context(openai: { api_key: 'tenant' })
    L.configuration.openai.api_key = 'global'
    client = ctx.use { L.new(:openai, model: 'gpt-4o') }

    assert_same ctx, client.context
    assert_equal 'tenant', client.reply(messages: user).text
    assert_equal 'global', L.new(:openai, model: 'gpt-4o').reply(messages: user).text
  end

  def test_a_context_copies_the_default_and_neither_changes_the_other
    L.configuration.openai.api_key = 'before'
    ctx = L.context
    ctx.configuration.openai.api_key = 'tenant'
    L.configuration.openai.api_key = 'after'

    assert_equal 'tenant', ctx.configuration.openai.api_key
    assert_equal 'after', L.configuration.openai.api_key
  end

  def test_a_child_context_starts_from_its_parent
    parent = L.context(openai: { api_key: 'p' }, default_provider: 'anthropic')
    child = parent.context(openai: { model: 'gpt-4o' })

    assert_equal 'p', child.configuration.openai.api_key
    assert_equal 'gpt-4o', child.configuration.openai.model
    assert_equal 'anthropic', child.configuration.default_provider
    assert_nil parent.configuration.openai.model
  end

  def test_an_unknown_provider_or_option_in_overrides_raises
    assert_raises(L::ConfigurationError) { L.context(opneai: { api_key: 'x' }) }
    assert_raises(L::ConfigurationError) { L.context(openai: { api_kye: 'x' }) }
    assert_raises(L::ConfigurationError) { L.context { |c| c.openai.api_kye = 'x' } }
  end

  def test_use_sets_the_current_context_and_restores_it
    ctx = L.context

    assert_same L.default_context, L.current_context
    ctx.use do
      assert_same ctx, L.current_context
      L.default_context.use { assert_same L.default_context, L.current_context }
      assert_same ctx, L.current_context
    end
    assert_same L.default_context, L.current_context
  end

  def test_threads_and_fibers_started_inside_use_inherit_it_and_others_do_not
    ctx = L.context
    queue = Queue.new
    outside = Thread.new { queue.pop && L.current_context }

    inside = ctx.use { [Thread.new { L.current_context }.value, Fiber.new { L.current_context }.resume] }
    queue << :go

    assert_equal [ctx, ctx], inside
    assert_same L.default_context, outside.value
  end

  def test_the_default_context_follows_the_configuration
    L.configuration.openai.api_key = 'live'

    assert_equal 'live', L.default_context.configuration.openai.api_key
    L.configuration = L::Configuration.new
    assert_nil L.default_context.configuration.openai.api_key
  end

  def test_entry_points_use_the_default_provider_and_model
    echo_keys
    ctx = L.context(default_provider: 'openai', openai: { api_key: 'k', model: 'gpt-4o' })

    assert_equal 'gpt-4o', ctx.client.model
    assert_equal 'k', ctx.complete('hi')
    assert_equal 'gpt-4o', ctx.chat.model
    assert_raises(ArgumentError) { L.context.complete('hi', provider: :openai) }
  end

  def test_the_embedding_model_is_used_for_embeddings
    stub_request(:post, 'https://api.openai.com/v1/embeddings').to_return do |request|
      model = JSON.parse(request.body)['model']
      { status: 200, headers: JSON_HEADERS, body: { model: model, data: [{ index: 0, embedding: [1.0] }] }.to_json }
    end
    ctx = L.context(openai: { api_key: 'k', model: 'gpt-4o', embedding_model: 'text-embedding-3-small' })

    assert_equal 'text-embedding-3-small', ctx.embed('a', provider: :openai).model
    assert_equal 'text-embedding-3-small', ctx.client(:openai).embedding('a').model
    assert_equal 'e', ctx.client(:openai, model: 'e').embedding('a').model
  end

  def test_with_context_moves_a_client_and_a_chat
    echo_keys
    a = L.context(openai: { api_key: 'a' })
    b = L.context(openai: { api_key: 'b' })
    chat = a.chat(provider: :openai, model: 'gpt-4o')

    assert_equal 'a', chat.ask('hi').text
    chat.with_context(b)
    assert_same b, chat.context
    assert_equal 'b', chat.ask('again').text
  end

  def test_clone_with_keeps_the_context
    ctx = L.context(anthropic: { api_key: 'ant' })
    clone = ctx.client(:openai, model: 'gpt-4o').clone_with(provider: :anthropic, model: 'claude-sonnet-4-6')

    assert_same ctx, clone.context
    assert_equal 'ant', clone.provider.api_key
  end

  def test_inspect_masks_keys
    ctx = L.context(name: 'acme', openai: { api_key: 'sk-proj-abcdefghijklmnop' })

    refute_includes ctx.inspect, 'abcdefghijklmnop'
    assert_includes ctx.inspect, 'mnop'
    assert_includes ctx.inspect, 'acme'
    refute_includes ctx.configuration.to_config.inspect, 'abcdefghijklmnop'
  end
end

# Settings that must not cross from one tenant to another.
class TestConfigContextSettings < Minitest::Test
  include ConfigContextHelpers

  def test_the_context_egress_policy_is_checked_and_a_client_cannot_widen_it
    echo_keys
    policy = L::Egress::Policy.allowlist.allow_base_url('https://api.openai.com/v1').allow_model('gpt-4o')
    ctx = L.context(openai: { api_key: 'k' }, egress_policy: policy)

    assert_raises(L::Egress::DeniedError) { ctx.client(:openai, model: 'gpt-5').reply(messages: user) }
    widened = ctx.client(:openai, model: 'gpt-5', egress_policy: L::Egress::Policy.enabled)
    assert_raises(L::Egress::DeniedError) { widened.reply(messages: user) }
    assert_equal 'k', ctx.client(:openai, model: 'gpt-4o').reply(messages: user).text
    assert_equal 'g', L.new(:openai, model: 'gpt-5', api_key: 'g').reply(messages: user).text
  end

  def test_redact_error_messages_is_per_context
    stub_request(:post, OPENAI).to_return(
      status: 400, headers: JSON_HEADERS,
      body: { error: { message: 'my secret prompt', type: 'invalid_request_error' } }.to_json
    )
    ctx = L.context(redact_error_messages: true, openai: { api_key: 'k' })

    redacted = assert_raises(L::Error) { ctx.client(:openai, model: 'gpt-4o').reply(messages: user) }
    plain = assert_raises(L::Error) { L.new(:openai, model: 'gpt-4o', api_key: 'k').reply(messages: user) }

    refute_includes redacted.message, 'secret'
    assert_includes plain.message, 'secret'
  end

  def test_the_logger_is_per_context
    echo_keys
    tenant_log = StringIO.new
    global_log = StringIO.new
    L.configuration.logger = Logger.new(global_log)
    ctx = L.context(openai: { api_key: 'k' }) { |c| c.logger = Logger.new(tenant_log) }

    ctx.client(:openai, model: 'gpt-4o').reply(messages: user)

    assert_match(/request/, tenant_log.string)
    assert_empty global_log.string
  end

  def test_transport_and_attachment_limits_are_per_context
    ctx = L.context(transport: { timeout: 7 }, attachment_max_bytes: 10)
    client = ctx.client(:openai, model: 'gpt-4o', api_key: 'k')

    assert_equal 7, client.provider.transport.timeout
    assert_equal 10, client.attachment_fetcher.max_bytes
    assert_equal 300, L.new(:openai, api_key: 'k').provider.transport.timeout
  end

  def test_assume_model_exists_is_per_context
    ctx = L.context(assume_model_exists: true)

    assert ctx.client(:openai, api_key: 'k').assume_model_exists?
    refute L.new(:openai, api_key: 'k').assume_model_exists?
    refute ctx.client(:openai, api_key: 'k', assume_model_exists: false).assume_model_exists?
  end

  def test_a_models_file_gives_the_context_its_own_registry
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'models.json')
      File.write(path, [{ id: 'tenant-model', provider: 'openai', context_window: 1234 }].to_json)
      ctx = L.context(models_file: path)

      assert_equal 1234, ctx.model_info('tenant-model', provider: :openai)&.context_window
      assert_nil L.model_info('tenant-model', provider: :openai)
      assert_equal(1234, ctx.use { L.model_info('tenant-model', provider: :openai)&.context_window })
    end
  end

  def test_base_url_is_per_context
    stub_request(:post, 'http://tenant.test/v1/chat/completions')
      .to_return(status: 200, headers: JSON_HEADERS, body: chat_body('tenant gateway').to_json)
    ctx = L.context(openai: { api_key: 'k', base_url: 'http://tenant.test/v1' })

    assert_equal 'tenant gateway', ctx.client(:openai, model: 'gpt-4o').reply(messages: user).text
    assert_equal 'https://api.openai.com/v1', L.new(:openai, api_key: 'k').provider.base_url
  end
end

# The config IR, files and precedence.
class TestConfigFile < Minitest::Test
  include ConfigContextHelpers

  def write(dir, name, text)
    File.join(dir, name).tap { |path| File.write(path, text) }
  end

  def test_precedence_is_defaults_then_file_then_env_then_code
    Dir.mktmpdir do |dir|
      path = write(dir, 'config.json', {
        default_provider: 'anthropic', transport: { timeout: 42 },
        providers: { openai: { api_key: 'from-file', model: 'file-model', organization: 'org-file' } }
      }.to_json)

      with_env('CLLM_CONFIG_FILE' => path, 'CLLM__OPENAI__API_KEY' => 'from-env') do
        config = L::Configuration.new

        assert_equal 'from-env', config.openai.api_key           # env over file
        assert_equal 'file-model', config.openai.model           # file over default
        assert_equal 'anthropic', config.default_provider
        assert_equal 42, config.transport.timeout
        assert_equal 30, config.transport.open_timeout           # default
        config.openai.api_key = 'from-code'
        assert_equal 'from-code', config.openai.api_key          # code over env
        assert_equal 'org-file', L::Client.new(:openai, context: L::ConfigContext.new(config)).provider.organization
      end
    end
  end

  def test_yaml_files_load
    Dir.mktmpdir do |dir|
      path = write(dir, 'config.yml', "providers:\n  anthropic:\n    api_key: yaml-key\nlog_level: debug\n")
      config = L::Configuration.new(file: path)

      assert_equal 'yaml-key', config.anthropic.api_key
      assert_equal :debug, config.log_level
    end
  end

  def test_an_unknown_key_in_a_file_raises
    Dir.mktmpdir do |dir|
      top = write(dir, 'a.json', { defualt_provider: 'x' }.to_json)
      option = write(dir, 'b.json', { providers: { openai: { api_kye: 'x' } } }.to_json)

      assert_raises(L::ConfigurationError) { L::Configuration.new(file: top) }
      assert_raises(L::ConfigurationError) { L::Configuration.new(file: option) }
    end
  end

  def test_an_empty_config_file_variable_reads_none
    with_env('CLLM_CONFIG_FILE' => '') { assert_nil L::Configuration.config_file }
  end

  def test_an_env_variable_naming_an_unknown_option_warns_and_is_skipped
    L::Configuration.warned_env.delete('CLLM__OPENAI__API_KYE')
    with_env('CLLM__OPENAI__API_KYE' => 'x') do
      key = :unset
      _, err = capture_io { key = L::Configuration.new.openai.api_key }

      assert_nil key
      assert_match(/ignoring CLLM__OPENAI__API_KYE/, err)
    end
  end

  def test_the_config_ir_round_trips
    config = L::Configuration.new(file: false)
    config.update(default_provider: 'anthropic', anthropic: { api_key: 'k', model: 'claude-sonnet-4-6' },
                  transport: { timeout: 60 }, egress_policy: { mode: 'allowlist', models: ['claude-sonnet-4-6'] },
                  redact_error_messages: true)
    ir = config.to_config

    assert_equal ir, L::Config.from_h(JSON.parse(ir.to_json))
    assert_equal 1, ir.to_h['v']
    copy = L::Configuration.new(file: false).update(ir.to_h)
    assert_equal 'k', copy.anthropic.api_key
    assert_equal ['claude-sonnet-4-6'], copy.egress_policy.models
  end

  def test_a_newer_version_raises
    assert_raises(L::ConfigurationError) { L::Config.from_h('v' => 99) }
  end
end

# Contexts reach tool worker threads and fallback models, with stubbed replies.
class TestConfigContextWithStubs < Minitest::Test
  include ConfigContextHelpers
  include Cosmos::Llm::TestHelper

  # A tool that runs a block.
  class Probe
    def initialize(name, &action)
      @name = name
      @action = action
    end

    def to_anthropic_schema = { name: @name, description: 'Probes', input_schema: { type: 'object' } }

    def call(_input) = @action.call
  end

  def teardown
    clear_replies
    super
  end

  def test_tools_on_worker_threads_run_in_the_chat_context
    ctx = L.context(name: 'tenant')
    seen = Queue.new
    stub_replies [tool_call(:a), tool_call(:b), tool_call(:c)], 'all done'
    probes = %w[a b c].map { |name| Probe.new(name) { seen << [L.current_context, Thread.current] && 'done' } }
    chat = ctx.chat(provider: :openai, model: 'gpt-4o').with_tools(*probes)
              .with_tool_options(concurrency: :threads, workers: 3)

    assert_equal 'all done', chat.ask('go').text
    results = Array.new(seen.size) { seen.pop }
    assert_equal 3, results.size
    results.map(&:first).each { |current| assert_same ctx, current }
    refute(results.all? { |_, thread| thread == Thread.current })
    assert_same L.default_context, L.current_context
  end

  def test_a_fallback_client_is_built_in_the_chat_context
    ctx = L.context(name: 'tenant')
    stub_replies error(L::RateLimitError, retry_after: 30), 'from the fallback'
    chat = ctx.chat(provider: :openai, model: 'gpt-4o')
              .with_fallbacks({ model: 'claude-haiku-4-5', provider: :anthropic })

    assert_equal 'from the fallback', chat.ask('hi').text
    clients = chat.instance_variable_get(:@fallback_clients).values
    refute_empty clients
    clients.each { |client| assert_same ctx, client.context }
  end

  def test_a_client_built_inside_a_tool_gets_the_tenant
    ctx = L.context(name: 'tenant')
    stub_replies tool_call(:inner), 'outer done'
    built = nil
    probe = Probe.new('inner') { (built = L.new(:anthropic)) && 'ok' }
    chat = ctx.chat(provider: :openai, model: 'gpt-4o').with_tools(probe)

    chat.ask('go')
    assert_same ctx, built.context
  end
end
