# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'webmock/minitest'

# Shared helpers for the Usage tests.
module UsageTestHelpers
  U = Cosmos::Llm::Usage
  P = Cosmos::Llm::Protocols
  CostStatus = Cosmos::Llm::CostStatus

  RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust/tests/golden', __dir__)

  def rust_golden(name)
    path = File.join(RUST_GOLDEN, "#{name}.json")
    skip 'Rust goldens not present' unless File.exist?(path)
    JSON.parse(File.read(path))
  end

  def counts(usage, *fields) = fields.map { |f| usage.public_send(f) }
end

# The Usage IR itself: the Rust golden shape, coercion, the legacy reader
# and nil-aware sums.
class TestUsage < Minitest::Test
  include UsageTestHelpers

  def test_round_trips_the_rust_usage_provenance_golden
    rust_golden('usage_provenance').each do |hash|
      usage = U.from_h(hash)

      assert_equal hash, usage.to_h
      assert_equal usage, U.from_h(JSON.parse(usage.to_json))
    end
  end

  def test_reads_the_rust_golden_provenance
    additive, charged, local = rust_golden('usage_provenance').map { |h| U.from_h(h) }

    assert_equal [:additive, CostStatus.unpriced(:not_reported)], [additive.accounting, additive.cost_status]
    assert_in_delta 0.00042, charged.cost
    assert charged.cost_status.available?
    assert_equal [:estimated, CostStatus.not_metered], [local.source, local.cost_status]
  end

  def test_uncached_and_native_input
    additive = U.from_h(rust_golden('usage_provenance').first)

    assert_equal [200, 200], [additive.uncached_input, additive.native_input_tokens]
  end

  def test_to_h_leaves_unreported_counts_out
    assert_equal({ 'total_tokens' => 3 }, U.new(total_tokens: 3).to_h)
  end

  def test_coerce_reads_raw_provider_hashes
    assert_equal 100, U.coerce('input_tokens' => 10, 'cache_read_input_tokens' => 90).prompt_tokens
    assert_equal 7, U.coerce('totalTokenCount' => 7).total_tokens
    assert_equal 3, U.coerce(prompt_tokens: 1, completion_tokens: 2).total_tokens
    assert_nil U.coerce({})
    assert_nil U.coerce(nil)
  end

  def test_index_reads_fields_and_legacy_names
    usage = P::AnthropicMessages.usage('input_tokens' => 10, 'output_tokens' => 5, 'cache_read_input_tokens' => 90)

    assert_equal [100, 105], [usage['prompt_tokens'], usage[:total_tokens]]
    assert_equal [10, 5], [usage['input_tokens'], usage['output_tokens']]
  end

  def test_message_meta_usage_round_trips
    message = P::AnthropicMessages.parse('content' => [{ 'type' => 'text', 'text' => 'hi' }],
                                         'usage' => { 'input_tokens' => 1, 'output_tokens' => 2 })
    back = Cosmos::Llm::Message.from_h(JSON.parse(message.to_json))

    assert_equal message.meta[:usage], back.meta[:usage]
  end

  def test_sum_is_nil_aware
    sum = U.new(prompt_tokens: 10, completion_tokens: 2, cache_read_tokens: 4) +
          U.new(prompt_tokens: 5, completion_tokens: 1)

    assert_equal [15, 3, 18, 4], counts(sum, :prompt_tokens, :completion_tokens, :total_tokens, :cache_read_tokens)
    assert_nil sum.reasoning_tokens, 'nil + nil stays nil'
    assert_equal :derived, sum.source
  end

  def test_sum_of_three_steps
    steps = [{ 'prompt_tokens' => 10, 'completion_tokens' => 3, 'total_tokens' => 13 },
             { 'input_tokens' => 20, 'output_tokens' => 4 }, nil]

    assert_equal [30, 7, 37], counts(U.sum(steps), :prompt_tokens, :completion_tokens, :total_tokens)
    assert_nil U.sum([nil, {}])
  end

  def test_cost_sum_tracks_partial_pricing
    priced = U.new(prompt_tokens: 1, completion_tokens: 1, cost: 0.5, cost_status: CostStatus.available)
    unpriced = U.new(prompt_tokens: 1, completion_tokens: 1)

    assert_equal CostStatus.unpriced(:partial), (priced + unpriced).cost_status
    assert_in_delta 0.5, (priced + unpriced).cost
    assert_nil (unpriced + unpriced).cost, 'an unknown cost stays nil, never 0'
  end

  def test_not_metered_calls_do_not_spoil_a_priced_sum
    priced = U.new(prompt_tokens: 1, completion_tokens: 1, cost: 0.5)
    local = U.new(prompt_tokens: 1, completion_tokens: 1, cost_status: CostStatus.not_metered)

    assert_equal CostStatus.available, (priced + local).cost_status
  end
end

# Each protocol's usage block mapped to the same fields.
class TestUsageProtocols < Minitest::Test
  include UsageTestHelpers

  def test_openai_usage_with_cached_and_reasoning_tokens
    usage = P::ChatCompletions.usage(
      'prompt_tokens' => 1000, 'completion_tokens' => 50, 'total_tokens' => 1050,
      'prompt_tokens_details' => { 'cached_tokens' => 800 }, 'completion_tokens_details' => { 'reasoning_tokens' => 20 }
    )

    assert_equal U.new(prompt_tokens: 1000, completion_tokens: 50, cache_read_tokens: 800, reasoning_tokens: 20,
                       accounting: :inclusive, source: :provider, cost_status: CostStatus.unpriced(:not_reported)),
                 usage
    assert_equal 200, usage.uncached_input
  end

  def test_anthropic_cache_tokens_land_in_their_buckets
    usage = P::AnthropicMessages.usage('input_tokens' => 200, 'output_tokens' => 10,
                                       'cache_read_input_tokens' => 800, 'cache_creation_input_tokens' => 0)

    assert_equal [1000, 800, 0, 1010], counts(usage, :prompt_tokens, :cache_read_tokens, :cache_write_tokens,
                                              :total_tokens)
    # The same record the Rust client writes for this report.
    assert_equal rust_golden('usage_provenance').first, usage.to_h
  end

  def test_anthropic_and_openai_reports_of_one_prompt_agree
    anthropic = P::AnthropicMessages.usage('input_tokens' => 200, 'output_tokens' => 10,
                                           'cache_read_input_tokens' => 800)
    openai = P::ChatCompletions.usage('prompt_tokens' => 1000, 'completion_tokens' => 10,
                                      'prompt_tokens_details' => { 'cached_tokens' => 800 })

    assert_equal counts(anthropic, :prompt_tokens, :uncached_input), counts(openai, :prompt_tokens, :uncached_input)
  end

  def test_gemini_adds_thoughts_to_completion_tokens
    usage = P::Gemini.usage('promptTokenCount' => 100, 'candidatesTokenCount' => 30, 'thoughtsTokenCount' => 20,
                            'cachedContentTokenCount' => 60, 'totalTokenCount' => 150)

    assert_equal [100, 50, 150, 60, 20],
                 counts(usage, :prompt_tokens, :completion_tokens, :total_tokens, :cache_read_tokens,
                        :reasoning_tokens)
  end

  def test_openrouter_reports_the_charged_cost
    usage = P::ChatCompletions.usage('prompt_tokens' => 1000, 'completion_tokens' => 10, 'total_tokens' => 1010,
                                     'prompt_tokens_details' => { 'cached_tokens' => 800 }, 'cost' => 0.00042)

    assert_equal rust_golden('usage_provenance')[1], usage.to_h
  end

  def test_xai_reports_cost_in_ticks
    usage = P::ChatCompletions.usage('prompt_tokens' => 1, 'completion_tokens' => 1, 'cost_in_usd_ticks' => 4_200_000)

    assert_in_delta 0.00042, usage.cost
  end

  def test_deepseek_cache_hits_are_cache_reads
    usage = P::ChatCompletions.usage('prompt_tokens' => 100, 'completion_tokens' => 1, 'prompt_cache_hit_tokens' => 64)

    assert_equal 64, usage.cache_read_tokens
  end

  def test_cohere_usage
    usage = P::CohereChat.usage('billed_units' => { 'input_tokens' => 5, 'output_tokens' => 2 },
                                'tokens' => { 'input_tokens' => 9, 'output_tokens' => 2 })

    assert_equal [9, 2, 11], counts(usage, :prompt_tokens, :completion_tokens, :total_tokens)
  end

  def test_missing_usage_is_nil
    assert_nil P::ChatCompletions.usage(nil)
    assert_nil P::AnthropicMessages.usage({})
    assert_nil P::Gemini.usage(nil)
  end

  def test_an_unreported_count_is_nil_not_zero
    usage = P::ChatCompletions.usage('total_tokens' => 9)

    assert_equal [nil, nil, nil], counts(usage, :prompt_tokens, :completion_tokens, :uncached_input)
  end

  {
    'chat_completions' => [P::ChatCompletions, 'openai'],
    'anthropic_messages' => [P::AnthropicMessages, 'anthropic'],
    'gemini' => [P::Gemini, 'google']
  }.each do |name, (klass, provider)|
    define_method("test_#{name}_responses_carry_usage") do
      body = JSON.parse(File.read(File.expand_path("../golden/protocols/#{name}_response.json", __dir__)))
      response = klass.new.wrap_chat(body, provider: provider)

      assert_equal 43, response.usage.total_tokens
      assert_equal response.usage, response.to_message.meta[:usage]
    end
  end

  def test_openrouter_asks_for_the_charged_cost
    stub = stub_request(:post, 'https://openrouter.ai/api/v1/chat/completions')
           .with { |req| JSON.parse(req.body)['usage'] == { 'include' => true } }
           .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                      body: { choices: [{ message: { role: 'assistant', content: 'ok' } }],
                              usage: { prompt_tokens: 3, completion_tokens: 1, cost: 0.001 } }.to_json)

    response = Cosmos::Llm::Providers::OpenRouter.new(api_key: 'k').completion(model: 'm', messages: [])

    assert_requested stub
    assert_in_delta 0.001, response.usage.cost
  end
end

# Cost estimated from a price table: nil when anything is unknown.
class TestCost < Minitest::Test
  include UsageTestHelpers

  def test_cost_prices_cache_reads_and_writes_separately
    pricing = Cosmos::Llm::Pricing.from_h(rust_golden('model_info')['pricing'])
    usage = U.new(prompt_tokens: 1_000_000, completion_tokens: 1_000_000, cache_read_tokens: 500_000,
                  cache_write_tokens: 100_000)
    cost = Cosmos::Llm::Cost.for(usage, pricing)

    assert_in_delta 16.725, cost.total # 0.4 * 3.0 + 0.5 * 0.3 + 0.1 * 3.75 + 15.0
    assert_equal [1.2, 'USD'], [cost.input.round(6), cost.currency]
  end

  def test_pricing_round_trips_the_rust_golden
    hash = rust_golden('model_info')['pricing']

    assert_equal hash, Cosmos::Llm::Pricing.from_h(hash).to_h
  end

  def test_unknown_pricing_gives_nil_cost
    assert_nil U.new(prompt_tokens: 10, completion_tokens: 5).estimate_cost(nil)
    assert_nil Cosmos::Llm::Cost.for(nil, { input: 1.0, output: 1.0 })
  end

  def test_a_model_with_no_price_is_unpriced_not_free
    usage = U.new(prompt_tokens: 1_000, completion_tokens: 1_000)
    unpriced = Cosmos::Llm::ModelInfo.new(id: 'm', provider: 'p')

    assert_nil unpriced.estimate_cost(usage)
    assert_equal CostStatus.unpriced(:no_pricing), unpriced.estimate_cost_status(usage)
    assert_equal CostStatus.available, Cosmos::Llm::Cost.status_for({ input: 1.0, output: 1.0 })
  end

  def test_unknown_counts_give_nil_cost
    assert_nil U.new(total_tokens: 15).estimate_cost(input: 1.0, output: 1.0)
  end

  def test_cache_prices_default_to_the_input_price
    cost = U.new(prompt_tokens: 1_000_000, completion_tokens: 0, cache_read_tokens: 1_000_000)
            .estimate_cost(input: 2.0, output: 8.0)

    assert_in_delta 2.0, cost.total
  end
end
