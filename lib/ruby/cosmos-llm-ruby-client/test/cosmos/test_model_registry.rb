# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'cosmos/llm/test_helper'
require 'cosmos/llm/model_registry/models_dev'

# Registries built in the tests, so none depends on the snapshot's contents.
module RegistryFixtures
  R = Cosmos::Llm::ModelRegistry
  M = Cosmos::Llm::ModelInfo

  SONNET_PRICE = { input: 3.0, output: 15.0, cache_read: 0.3, cache_write: 3.75 }.freeze

  MODELS = [
    { id: 'claude-sonnet-4-5', provider: 'anthropic', context_window: 200_000, max_output_tokens: 64_000,
      supports_tools: true, supports_images: true, supports_reasoning: true, pricing: SONNET_PRICE },
    { id: 'claude-sonnet-4', provider: 'anthropic', context_window: 200_000, pricing: SONNET_PRICE },
    { id: 'anthropic/claude-sonnet-4.5', provider: 'openrouter', context_window: 1_000_000,
      pricing: { input: 3.0, output: 15.0 } },
    { id: 'openai/gpt-4o', provider: 'openrouter', context_window: 128_000 },
    { id: 'gpt-4o', provider: 'opencode', context_window: 1 },
    { id: 'gpt-4o', provider: 'openai', context_window: 128_000, supports_tools: true, supports_images: true,
      pricing: { input: 2.5, output: 10.0, cache_read: 1.25 } },
    { id: 'gpt-4o-mini', provider: 'openai', context_window: 128_000, pricing: { input: 0.15, output: 0.6 } },
    { id: 'o3', provider: 'openai', supports_images: true },
    { id: 'o3-mini', provider: 'openai' },
    { id: 'gpt-json-only', provider: 'openai', context_window: 8_000, supports_structured_output: false },
    { id: 'gpt-schema', provider: 'openai', context_window: 8_000, supports_structured_output: true }
  ].freeze

  ALIASES = {
    'claude-sonnet-4-5' => { 'anthropic' => 'claude-sonnet-4-5', 'openrouter' => 'anthropic/claude-sonnet-4.5' },
    'gpt-4o' => { 'openai' => 'gpt-4o', 'openrouter' => 'openai/gpt-4o' }
  }.freeze

  def registry = R.new(MODELS, aliases: ALIASES)

  def tokens(prompt, completion, **more)
    Cosmos::Llm::Usage.new(prompt_tokens: prompt, completion_tokens: completion, **more)
  end
end

# Lookup: by id, by alias, normalized, by prefix, and the provider tie-break.
class TestModelRegistryLookup < Minitest::Test
  include RegistryFixtures

  def test_find_by_exact_id
    info = registry.find('claude-sonnet-4-5')

    assert_equal ['anthropic', 200_000, 64_000], [info.provider, info.context_window, info.max_output_tokens]
    assert_nil registry.find('no-such-model')
    assert_nil registry.find('')
  end

  def test_an_alias_resolves_to_each_providers_own_id
    assert_equal 'anthropic/claude-sonnet-4.5', registry.find('claude-sonnet-4-5', provider: :openrouter).id
    assert_equal 'openai/gpt-4o', registry.find('gpt-4o', provider: 'openrouter').id
    assert_equal 'claude-sonnet-4-5', registry.find('claude-sonnet-4.5').id, 'dots match dashes'
  end

  def test_the_first_party_provider_wins_a_tie
    assert_equal 'openai', registry.find('gpt-4o').provider
    assert_equal 'anthropic', registry.find('anthropic/claude-sonnet-4.5', provider: :anthropic).provider
    assert_equal 'opencode', registry.find('gpt-4o', provider: :opencode).provider
  end

  def test_provider_restricts_the_search
    assert_nil registry.find('claude-sonnet-4-5', provider: :openai)
    assert_nil registry.find('gpt-4o-mini', provider: :anthropic)
    assert_equal 'openai', registry.find_any('gpt-4o-mini', provider: :anthropic).provider
  end

  def test_a_normalized_id_is_returned_as_asked
    info = registry.find('openai/gpt-4o:free')

    assert_equal ['openai/gpt-4o:free', 'openai', 128_000], [info.id, info.provider, info.context_window]
  end

  def test_a_dated_variant_finds_its_family
    dated = registry.find('claude-sonnet-4-5-20991231')

    assert_equal ['claude-sonnet-4-5-20991231', 200_000], [dated.id, dated.context_window]
  end

  def test_the_longest_prefix_wins_at_a_dash_boundary
    assert_in_delta 0.15, registry.find('gpt-4o-mini-2024-07-18').pricing.input
    refute registry.find('o3-mini').supports_images, 'o3 must not capture o3-mini'
    assert_nil registry.find('gpt-4omni')
  end

  def test_supports
    assert registry.supports?('gpt-4o', :vision)
    assert registry.supports?('claude-sonnet-4-5', :thinking)
    refute registry.supports?('gpt-4o-mini', :tools)
    assert_nil registry.supports?('nope', :tools)
  end

  def test_capabilities
    info = registry.find('gpt-4o')

    assert_equal %i[tools images], info.capabilities
    assert_raises(ArgumentError) { info.supports?(:teleport) }
  end

  def test_filters
    assert_equal %w[gpt-4o gpt-4o-mini o3 o3-mini gpt-json-only gpt-schema], registry.for_provider(:openai).map(&:id)
    assert_equal ['gpt-4o'], registry.supporting(:tools, :images, provider: :openai).map(&:id)
    assert_includes registry.providers, 'openrouter'
  end
end

# Overrides: a user file and code beat the snapshot.
class TestModelRegistryOverrides < Minitest::Test
  include RegistryFixtures

  OVERRIDE = {
    'models' => [{ 'id' => 'gpt-4o', 'provider' => 'openai', 'context_window' => 64_000,
                   'pricing' => { 'input' => 1.0 } },
                 { 'id' => 'my-local-model', 'context_window' => 32_768, 'supports_tools' => true }],
    'aliases' => { 'local' => { 'openai' => 'gpt-4o' } }
  }.freeze

  def with_files(override)
    Dir.mktmpdir do |dir|
      snap = File.join(dir, 'models.json')
      user = File.join(dir, 'user.json')
      File.write(snap, JSON.generate(registry.to_h))
      File.write(user, JSON.generate(override))
      yield R.load(snapshot: snap, overrides: [user, File.join(dir, 'missing.json')])
    end
  end

  def test_a_user_override_file_beats_the_snapshot
    with_files(OVERRIDE) do |reg|
      info = reg.find('gpt-4o')

      assert_equal [64_000, 1.0, 10.0], [info.context_window, info.pricing.input, info.pricing.output]
      assert info.supports_tools, 'fields the override leaves out keep their value'
      assert_equal 'gpt-4o', reg.find('local').id
    end
  end

  def test_an_entry_without_a_provider_serves_any_provider
    with_files(OVERRIDE) do |reg|
      local = reg.find('my-local-model', provider: :openai)

      assert_equal [32_768, nil], [local.context_window, local.provider]
    end
  end

  def test_a_bare_list_overrides_too
    with_files([{ 'id' => 'o3', 'context_window' => 200_000 }]) do |reg|
      assert_equal 200_000, reg.find('o3').context_window
      assert_equal 'openai', reg.find('o3').provider, 'a provider-less override changes the existing entry'
    end
  end

  def test_price_sets_some_prices
    info = registry.price('gpt-4o', provider: :openai, output: 8.0).find('gpt-4o')

    assert_equal [2.5, 8.0], [info.pricing.input, info.pricing.output]
  end

  def test_register_adds_an_entry
    reg = registry.register(M.new(id: 'new-model', provider: 'openai', context_window: 10))

    assert_equal 10, reg.find('new-model').context_window
  end

  def test_a_newer_snapshot_is_refused
    assert_raises(ArgumentError) { R.from_h('v' => R::SNAPSHOT_VERSION + 1, 'models' => []) }
    assert_equal 0, R.load(snapshot: nil, overrides: []).size
  end
end

# refresh!: live lists replace a provider's entries; a failure keeps them.
class TestModelRegistryRefresh < Minitest::Test
  include RegistryFixtures

  LIVE = lambda do |slug|
    raise Cosmos::Llm::Error, 'boom' if slug == 'anthropic'

    %w[gpt-4o gpt-4o-mini-2099-01-01 brand-new]
  end

  def setup
    @reg = registry
    @report = @reg.refresh!(providers: %i[openai anthropic], fetch: LIVE)
  end

  def test_a_provider_that_fails_keeps_its_previous_entries
    assert_kind_of Cosmos::Llm::Error, @report['anthropic']
    assert_equal %w[claude-sonnet-4-5 claude-sonnet-4], @reg.for_provider(:anthropic).map(&:id)
  end

  def test_a_provider_that_answers_is_replaced_by_its_list
    assert_equal 3, @report['openai']
    assert_equal %w[gpt-4o gpt-4o-mini-2099-01-01 brand-new], @reg.for_provider(:openai).map(&:id)
  end

  def test_listed_ids_keep_or_borrow_their_data
    assert_in_delta 2.5, @reg.find('gpt-4o').pricing.input
    assert_in_delta 0.15, @reg.find('gpt-4o-mini-2099-01-01').pricing.input, 1e-9, 'filled from its family'
    refute_predicate @reg.find('brand-new', provider: :openai), :known?
  end

  def test_an_empty_list_keeps_the_previous_entries
    reg = registry
    report = reg.refresh!(providers: [:openai], fetch: ->(_slug) { [] })

    assert_kind_of RuntimeError, report['openai']
    assert_equal 6, reg.for_provider(:openai).size
  end
end

# ModelInfo as data.
class TestModelInfo < Minitest::Test
  include RegistryFixtures

  def test_round_trips_through_to_h
    info = registry.find('claude-sonnet-4-5')

    assert_equal info, M.from_h(JSON.parse(JSON.generate(info.to_h)))
    refute info.to_h.key?('kind'), 'chat is the default kind'
    refute M.new(id: 'x').to_h.key?('supports_tools'), 'false flags are left out, as Rust defaults them'
  end

  def test_a_partial_entry_has_defaults
    info = M.from_h('id' => 'my-local-model', 'context_window' => 32_768, 'unknown_field' => 1)

    assert_equal [32_768, nil, false, 'chat'], [info.context_window, info.pricing, info.supports_images, info.kind]
    refute_predicate M.new(id: 'x'), :known?
  end

  def test_estimate_cost_uses_the_cache_prices
    usage = tokens(1_000_000, 1_000_000, cache_read_tokens: 500_000, cache_write_tokens: 100_000)

    cost = registry.find('claude-sonnet-4-5').estimate_cost(usage)

    assert_in_delta (0.4 * 3.0) + (0.5 * 0.3) + (0.1 * 3.75) + 15.0, cost.total
  end

  def test_an_unpriced_model_costs_nil_not_zero
    assert_nil registry.find('o3').estimate_cost(tokens(1, 1))
  end
end

# Cost through the registry.
class TestCostFromRegistry < Minitest::Test
  include RegistryFixtures

  def test_cost_for_takes_a_model_info_or_a_model_name
    usage = tokens(1_000_000, 1_000_000)

    assert_in_delta 12.5, Cosmos::Llm::Cost.for(usage, registry.find('gpt-4o')).total
    assert_in_delta 12.5, Cosmos::Llm::Cost.for_model(usage, 'gpt-4o', registry: registry).total
    assert_nil Cosmos::Llm::Cost.for_model(usage, 'unknown', registry: registry)
  end

  def test_sum_is_nil_when_any_part_is_unknown
    cost = Cosmos::Llm::Cost.new(input: 1.0, output: 2.0, cache_read: 0.0, cache_write: 0.0)

    assert_in_delta 6.0, Cosmos::Llm::Cost.sum([cost, cost]).total
    assert_in_delta 6.0, (cost + cost).total
    assert_nil Cosmos::Llm::Cost.sum([cost, nil])
    assert_nil Cosmos::Llm::Cost.sum([])
  end
end

# chat.cost and client.model_info.
class TestChatCost < Minitest::Test
  include RegistryFixtures
  include Cosmos::Llm::TestHelper

  def setup
    @saved = Cosmos::Llm.model_registry
    Cosmos::Llm.model_registry = registry
  end

  def teardown
    Cosmos::Llm.model_registry = @saved
  end

  def test_each_reply_is_priced_at_the_model_that_wrote_it
    stub_replies(reply('a', usage: tokens(1_000_000, 0)), reply('b', usage: tokens(0, 1_000_000))) do
      chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o')
      chat.ask('one')
      chat.with_model('claude-sonnet-4-5-20991231', provider: :anthropic).ask('two')

      assert_in_delta 2.5 + 15.0, chat.cost.total
      assert_equal 200_000, chat.model_info.context_window
    end
  end

  def test_an_unpriced_model_makes_the_cost_unknown
    stub_replies(reply('a', usage: tokens(10, 10))) do
      chat = Cosmos::Llm.chat(provider: :openai, model: 'o3')

      assert_nil chat.cost, 'no reply yet'
      chat.ask('one')

      assert_nil chat.cost
    end
  end

  def test_structured_output_asks_the_registry
    client = Cosmos::Llm.new(:openai, api_key: 'k')

    refute client.structured_output?('gpt-json-only'), 'the registry says it has none'
    assert client.structured_output?('gpt-schema')
    assert client.structured_output?('o3'), 'not stated: the wire format decides'
    assert client.structured_output?('unknown-model')
    refute Cosmos::Llm.new(:cohere, api_key: 'k').structured_output?('gpt-schema'), 'no wire format'
  end

  def test_structured_output_is_tri_state_in_the_data
    info = registry.find('gpt-json-only')

    assert_equal [false, false, nil], [info.supports_structured_output, info.to_h['supports_structured_output'],
                                       registry.find('o3').supports_structured_output]
    assert_equal info, M.from_h(info.to_h)
  end

  def test_client_model_info
    assert_equal 'anthropic/claude-sonnet-4.5', Cosmos::Llm.new(:openrouter, model: 'claude-sonnet-4-5').model_info.id
    assert_nil Cosmos::Llm.new(:openai).model_info
  end
end

# The models.dev converter.
class TestModelsDev < Minitest::Test
  DEV = Cosmos::Llm::ModelRegistry::ModelsDev
  FIXTURE = File.expand_path('../golden/models_dev/api.json', __dir__)
  SNAPSHOT = DEV.convert(JSON.parse(File.read(FIXTURE)), generated_at: '2026-11-27').freeze

  def converted = Cosmos::Llm::ModelRegistry.from_h(SNAPSHOT)

  def test_convert_keeps_our_providers_and_text_kinds
    ids = SNAPSHOT['models'].map { |m| [m['provider'], m['id']] }

    assert_equal [%w[anthropic claude-sonnet-4-5], %w[openai gpt-4o], %w[openai o9-preview],
                  %w[openai text-embedding-3-small], %w[openrouter anthropic/claude-sonnet-4.5],
                  %w[openrouter openai/gpt-4o]], ids
    assert_equal 1, SNAPSHOT['v']
  end

  def test_convert_maps_limits_and_flags
    sonnet = converted.find('claude-sonnet-4-5')

    assert_equal [200_000, 64_000, 'claude-sonnet', '2025-07'],
                 [sonnet.context_window, sonnet.max_output_tokens, sonnet.family, sonnet.knowledge_cutoff]
    assert_equal %i[tools images reasoning prompt_cache structured_output pdf], sonnet.capabilities
    assert_equal [{ 'type' => 'budget_tokens' }], sonnet.reasoning_options
  end

  def test_convert_maps_prices
    assert_equal({ 'input' => 3.0, 'output' => 15.0, 'cache_read' => 0.3, 'cache_write' => 3.75 },
                 converted.find('claude-sonnet-4-5').pricing.to_h)
    embedding = converted.find('text-embedding-3-small')

    assert_equal ['embedding', 0.0], [embedding.kind, embedding.pricing.output]
  end

  def test_unknown_limits_and_prices_are_nil
    preview = converted.find('o9-preview')

    assert_equal [nil, nil, 'beta'], [preview.max_output_tokens, preview.pricing, preview.status]
  end

  def test_aliases_come_from_canonical_ids
    assert_equal({ 'claude-sonnet-4-5' => { 'anthropic' => 'claude-sonnet-4-5',
                                            'openrouter' => 'anthropic/claude-sonnet-4.5' },
                   'gpt-4o' => { 'openai' => 'gpt-4o', 'openrouter' => 'openai/gpt-4o' } }, SNAPSHOT['aliases'])
  end

  def test_dump_is_the_snapshot_as_json
    assert_equal SNAPSHOT, JSON.parse(DEV.dump(SNAPSHOT))
  end
end

# The shared snapshot file the Rust crate owns.
class TestSharedModelSnapshot < Minitest::Test
  PATH = Cosmos::Llm::ModelRegistry::SNAPSHOT_PATH

  def test_the_shared_snapshot_loads_without_the_network
    assert File.file?(PATH), "#{PATH} is missing; run rake models:refresh"
    reg = Cosmos::Llm::ModelRegistry.load(snapshot: PATH, overrides: [])

    assert_operator reg.size, :>, 100
    assert(reg.for_provider(:anthropic).any? { |m| m.pricing && m.context_window })
  end

  def test_one_entry_per_provider_and_id
    reg = Cosmos::Llm::ModelRegistry.load(snapshot: PATH, overrides: [])

    assert_equal reg.size, reg.map { |m| [m.provider, m.id] }.uniq.size
  end
end
