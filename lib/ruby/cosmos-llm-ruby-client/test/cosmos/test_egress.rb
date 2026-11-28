# frozen_string_literal: true

require_relative '../test_helper'
require 'webmock/minitest'
require 'cosmos/llm/client'

# The egress policy as data: checks, normalization and the Rust serde shape.
class TestEgressPolicy < Minitest::Test
  Egress = Cosmos::Llm::Egress
  Policy = Egress::Policy
  RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust/tests/golden', __dir__)

  def golden(name)
    JSON.parse(File.read(File.join(RUST_GOLDEN, "#{name}.json")))
  end

  def test_default_allows_everything
    policy = Policy.new
    assert_equal :enabled, policy.mode
    assert_nil policy.check(:completion, nil, 'any')
  end

  def test_disabled_denies_everything
    assert_equal Egress::Denial.new(type: :disabled), Policy.disabled.check(:models, 'https://x', nil)
  end

  def test_normalized_url_matches_allowlist
    policy = Policy.allowlist.allow_base_url('https://api.example.com/v1').allow_model('m')
    assert policy.allows?(:completion, 'https://api.example.com/v1/?x=1#a', 'm')
    messy = Policy.allowlist.allow_base_url('https://api.example.com/v1/#frag')
    assert messy.allows?(:models, 'https://api.example.com/v1', nil)
  end

  def test_allowlist_denials_are_typed
    policy = Policy.allowlist.allow_base_url('https://api.example.com/v1').allow_model('m').deny_route(:models)
    assert_equal({ 'type' => 'route_denied', 'route' => 'models' },
                 policy.check(:models, 'https://api.example.com/v1', nil).to_h)
    assert_equal({ 'type' => 'base_url_unknown' }, policy.check(:completion, nil, 'm').to_h)
    assert_equal({ 'type' => 'base_url_not_allowed', 'base_url' => 'https://evil.example/v1' },
                 policy.check(:stream, 'https://evil.example/v1/', 'm').to_h)
    refute policy.allows?(:completion, 'https://api.example.com/v2', 'm')
  end

  def test_empty_allowlist_fails_closed
    refute Policy.allowlist.allows?(:completion, 'https://a', 'm')
    assert_equal Egress::Denial.new(type: :model_not_allowed, model: 'm'),
                 Policy.allowlist.allow_base_url('https://a').check(:completion, 'https://a', 'm')
  end

  def test_normalize_keeps_path_case_and_handles_bare_hosts
    assert_equal 'http://host:8080/V1', Egress.normalize_base_url('http://Host:8080/V1/')
    assert_equal 'https://a.b', Egress.normalize_base_url('  https://a.b  ')
    assert_equal 'https://a.b', Egress.normalize_base_url('https://a.b///')
    assert_equal 'https://api.example.com/v1', Egress.normalize_base_url('HTTPS://API.Example.com/v1/?x=1#a')
  end

  def test_serde_shape
    policy = Policy.from_json('{"mode":"allowlist","base_urls":["https://a"],"deny_routes":["stream"]}')
    assert_equal :allowlist, policy.mode
    assert_equal [:stream], policy.deny_routes
    assert_equal Policy.new, Policy.from_h({})
    assert_raises(ArgumentError) { Policy.from_h('mode' => 'sometimes') }
    assert_raises(ArgumentError) { Policy.from_h('deny_routes' => ['uploads']) }
  end

  def test_rust_golden_files_round_trip
    json = golden('egress_policy')
    assert_equal json, Policy.from_h(json).to_h
    assert_equal ['models'], Policy.from_h(json).to_h['deny_routes']
    denial_json = golden('egress_denial')
    assert_equal denial_json, Egress::Denial.from_h(denial_json).to_h
    assert_equal 'base URL https://proxy.internal/v1 is not allowlisted', Egress::Denial.from_h(denial_json).to_s
  end

  def test_tool_routes_are_checked_like_any_other
    p = Policy.allowlist.allow_base_url('https://api.tavily.com').deny_route(:fetch)

    assert_nil p.check(:search, 'https://api.tavily.com/', nil)
    assert_equal({ 'type' => 'route_denied', 'route' => 'fetch' }, p.check(:fetch, 'https://api.tavily.com', nil).to_h)
    assert_equal({ 'mode' => 'enabled', 'deny_routes' => %w[search] }, Policy.new(deny_routes: ['search']).to_h)
  end

  def test_origin_is_scheme_host_and_a_non_default_port
    assert_equal 'https://docs.rs', Egress.origin('https://DOCS.rs:443/serde/latest?x#y')
    assert_equal 'http://127.0.0.1:1', Egress.origin('http://127.0.0.1:1/x')
    assert_equal 'https://evil.com', Egress.origin('https://docs.rs@evil.com/')
    assert_nil Egress.origin('https://evil.com\\@docs.rs/')
    assert_nil Egress.origin('not a url')
  end

  def test_a_page_is_checked_by_its_origin
    p = Policy.allowlist.allow_base_url('https://docs.rs')

    assert_nil Egress.check_page(p, 'https://docs.rs/serde')
    assert_equal :base_url_not_allowed, Egress.check_page(p, 'https://docs.rs.evil.com/').type
    assert_equal :base_url_unknown, Egress.check_page(p, 'mailto:a@b').type
  end
end

# The client checks its egress policy before every request, and a denial
# sends nothing.
class TestEgressClient < Minitest::Test
  Egress = Cosmos::Llm::Egress
  Policy = Egress::Policy
  OPENAI = 'https://api.openai.com/v1'
  OK_BODY = { choices: [{ message: { role: 'assistant', content: 'ok' } }] }.to_json
  MESSAGES = [{ role: 'user', content: 'hi' }].freeze

  def setup
    WebMock.disable_net_connect!
    @stub = stub_request(:post, "#{OPENAI}/chat/completions")
            .to_return(status: 200, body: OK_BODY, headers: { 'Content-Type' => 'application/json' })
  end

  def teardown
    WebMock.reset!
  end

  def client(policy = nil)
    options = { api_key: 'sk-test', model: 'gpt-4o' }
    options[:egress_policy] = policy if policy
    Cosmos::Llm::Client.new(:openai, options)
  end

  def denial(&block)
    err = assert_raises(Egress::DeniedError, &block)
    assert_equal 'openai', err.provider
    assert_not_requested @stub
    err.reason
  end

  def wrong_model
    client.with_egress_policy(Policy.allowlist.allow_base_url(OPENAI).allow_model('gpt-4o-mini'))
  end

  def test_default_policy_changes_nothing
    assert_equal 'ok', client.complete('hi')
    assert_requested @stub
    assert_equal Policy.new, client.egress_policy
  end

  def test_allowlisted_url_with_query_and_fragment_is_sent
    policy = Policy.allowlist.allow_base_url("#{OPENAI}/?x=1#a").allow_model('gpt-4o')
    assert_equal 'ok', client(policy).complete('hi')
    assert_requested @stub
  end

  def test_disabled_sends_nothing
    assert_equal :disabled, denial { client(Policy.disabled).complete('hi') }.type
  end

  def test_every_request_kind_is_checked
    expected = Egress::Denial.new(type: :model_not_allowed, model: 'gpt-4o')
    assert_equal(expected, denial { wrong_model.completion(messages: MESSAGES) })
    assert_equal(expected, denial { wrong_model.chat(messages: MESSAGES) })
    assert_equal(expected, denial { wrong_model.stream(messages: MESSAGES) { nil } })
  end

  def test_embeddings_are_checked
    assert_equal(:model_not_allowed, denial { wrong_model.embed(model: 'text-embedding-3-small', input: 'x') }.type)
  end

  def test_model_listing_route_can_be_denied
    no_listing = client({ 'mode' => 'allowlist', 'base_urls' => [OPENAI], 'deny_routes' => ['models'] })
    assert_equal(Egress::Denial.new(type: :route_denied, route: :models), denial { no_listing.models })
  end

  def test_other_base_url_is_denied
    proxy = client(Policy.allowlist.allow_base_url('https://api.openai.com/v2').allow_model('gpt-4o'))
    assert_equal({ 'type' => 'base_url_not_allowed', 'base_url' => OPENAI }, denial { proxy.complete('hi') }.to_h)
  end

  def test_overridden_base_url_is_what_gets_checked
    provider = Cosmos::Llm::Providers::Anthropic.new(api_key: 'k', base_url: 'https://proxy.internal/')
    assert_equal 'https://proxy.internal/', Egress.base_url_for(provider)
    isoquant = Cosmos::Llm::Providers::Isoquant.new(api_key: 'k', base_url: 'https://iq.internal/v1')
    assert_equal 'https://iq.internal/v1', Egress.base_url_for(isoquant)
    assert_equal OPENAI, Egress.base_url_for(Cosmos::Llm::Providers::OpenAI.new(api_key: 'k'))
    assert_nil Egress.base_url_for(Object.new)
  end

  def test_allowlist_denies_a_provider_without_a_base_url
    c = client(Policy.allowlist.allow_model('gpt-4o'))
    c.instance_variable_set(:@provider, Object.new)
    assert_equal :base_url_unknown, assert_raises(Egress::DeniedError) { c.complete('hi') }.reason.type
  end

  def test_policy_survives_provider_switch_and_clone
    policy = Policy.disabled
    c = client(policy)
    assert_same policy, c.with_provider(:anthropic).egress_policy
    assert_equal policy, c.clone_with.egress_policy
    refute c.provider.respond_to?(:egress_policy)
  end

  def test_denied_error_is_a_local_error
    err = Egress::DeniedError.new('openai', Egress::Denial.new(type: :disabled))
    assert_kind_of Cosmos::Llm::LocalError, err
    refute_kind_of Cosmos::Llm::Error, err
    assert_equal 'openai egress denied: egress is disabled', err.message
  end
end
