# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module Tool
      class TestIdempotencyKeys < Minitest::Test
        def test_a_failure_is_not_recorded_and_a_success_is
          keys = IdempotencyKeys.new(2)
          assert_raises(RuntimeError) { keys.commit_after_success('a') { raise 'timeout' } }
          refute keys.include?('a'), 'a failure can be retried'

          assert_equal :done, keys.commit_after_success('a') { :done }
          assert keys.include?('a'), 'a success is not repeated'

          keys.record('b')
          keys.record('c')
          refute keys.include?('a'), 'evicted at capacity'
        end

        def test_rerecording_refreshes_a_key
          keys = IdempotencyKeys.new(2)
          keys.record('a').record('b').record('a').record('c')
          assert keys.include?('a')
          refute keys.include?('b')
          assert_equal 2, keys.size
          assert_equal %w[a c], keys.to_a
        end

        def test_forget_and_zero_capacity
          keys = IdempotencyKeys.new(0)
          assert_equal 1, keys.capacity
          keys.record('a')
          assert keys.forget('a')
          refute keys.forget('a')
          assert keys.empty?
          assert_equal IdempotencyKeys::DEFAULT_CAPACITY, IdempotencyKeys.new.capacity
        end
      end
    end
  end
end
