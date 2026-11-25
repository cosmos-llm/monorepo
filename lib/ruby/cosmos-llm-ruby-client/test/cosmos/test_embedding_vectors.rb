# frozen_string_literal: true

require 'minitest/autorun'
require 'cosmos/llm/providers/embedding_vectors'
require 'cosmos/llm/providers/cohere'

class TestEmbeddingVectors < Minitest::Test
  def from_data(data)
    Cosmos::Llm::Providers::EmbeddingVectors.from_data(data)
  end

  def test_orders_by_index
    data = { 'data' => [{ 'index' => 1, 'embedding' => [2] }, { 'index' => 0, 'embedding' => [1] }] }

    assert_equal [[1], [2]], from_data(data)
  end

  def test_keeps_response_order_without_index
    data = { 'data' => [{ 'embedding' => [1] }, { 'embedding' => [2] }] }

    assert_equal [[1], [2]], from_data(data)
  end

  def test_missing_data_is_empty
    assert_equal [], from_data({})
  end

  def test_cohere_batch_keeps_every_vector
    response = Cosmos::Llm::Providers::Cohere::CohereEmbeddingResponse.new(
      'embeddings' => { 'float' => [[0.1], [0.2]] }
    )

    assert_equal [[0.1], [0.2]], response.embeddings
    assert_equal [0.1], response.embedding
  end
end
