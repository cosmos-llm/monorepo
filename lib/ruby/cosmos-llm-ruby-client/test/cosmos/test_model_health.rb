# frozen_string_literal: true

require 'test_helper'
require 'json'

# ModelHealth, the Ruby port of the Rust health registry.
class TestModelHealth < Minitest::Test
  L = Cosmos::Llm
  RUST_GOLDEN = File.expand_path('../../../../rust/cosmos-llm-rust/tests/golden', __dir__)

  def setup
    @now = 1_000
    @health = L::ModelHealth.new(clock: -> { @now })
  end

  def test_a_mark_sidelines_a_model_until_it_expires
    @health.mark('model-a', source: :conformance, reason: 'warning', ttl: 60)

    assert_equal 'model-b', @health.first_healthy(%w[model-a model-b])
    assert_equal %w[model-b], @health.healthy(%w[model-a model-b])
    @now = 61_000

    assert_equal 'model-a', @health.first_healthy(%w[model-a model-b])
    assert_empty @health.marks
  end

  def test_mark_failure_only_for_categories_that_implicate_the_model
    assert_equal 'server', @health.mark_failure('m', :server, ttl: 10).reason
    assert_nil @health.mark_failure('n', :invalid_request)
    assert_nil @health.mark_failure('n', :authentication)
    assert_nil @health.mark_failure('n', :cancelled)
    assert @health.degraded?('m')
    refute @health.degraded?('n')
  end

  def test_implicating_matches_the_rust_list
    assert_equal %i[model_not_found server rate_limit timeout network empty_output invalid_response streaming],
                 L::ModelHealth::IMPLICATING
    assert(L::ModelHealth::IMPLICATING.all? { |c| L::Failure::CATEGORIES.include?(c) })
  end

  def test_clear_and_a_zero_ttl
    @health.mark('m', source: :manual, reason: 'x', ttl: 0)

    refute @health.degraded?('m')
    @health.mark('m', source: :manual, reason: 'x', ttl: 5)

    assert @health.clear('m')
    refute @health.clear('m')
  end

  def test_rust_golden_round_trips_and_loads_live_marks_only
    golden = JSON.parse(File.read(File.join(RUST_GOLDEN, 'health_marks.json')))
    marks = golden.map { |h| L::HealthMark.from_h(h) }

    assert_equal golden, marks.map(&:to_h)
    @now = 1_795_797_000_000 # after both were marked, before either expires
    @health.load(marks)

    assert_equal ['anthropic/claude-sonnet-5-5', 'openai/gpt-5'], @health.marks.map(&:model)
    @now = 1_795_800_000_000

    assert_equal ['anthropic/claude-sonnet-5-5'], @health.marks.map(&:model)
  end

  def test_a_mark_rejects_an_unknown_source
    assert_raises(ArgumentError) { @health.mark('m', source: :rumour, reason: 'x') }
  end
end
