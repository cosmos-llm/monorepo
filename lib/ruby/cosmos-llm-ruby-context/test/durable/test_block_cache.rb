# frozen_string_literal: true

require 'test_helper'

module Cosmos
  module Llm
    module Context
      # The +cache:+ hint a block stores for prompt caching.
      class TestBlockCache < Minitest::Test
        def test_the_dsl_stores_the_hint
          builder = Builder.new { block :system, 'Rules.', cache: true }

          assert_equal :ephemeral, builder.blocks.first.cache_hint
        end

        def test_ttls_map_to_hints
          assert_equal :ephemeral, Block.new(:system, 'x', cache: '5m').cache_hint
          assert_equal :ephemeral_long, Block.new(:system, 'x', cache: '1h').cache_hint
          assert_nil Block.new(:system, 'x', cache: false).cache_hint
          assert_nil Block.new(:system, 'x').cache_hint
        end

        def test_an_unknown_hint_is_rejected
          assert_raises(ValidationError) { Block.new(:system, 'x', cache: '2d') }
        end
      end
    end
  end
end
