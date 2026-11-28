# frozen_string_literal: true

require 'test_helper'
require 'webmock/minitest'

module EmbeddingTestHelpers
  E = Cosmos::Llm::Embedding
  JSON_HEADERS = { 'Content-Type' => 'application/json' }.freeze
  OPENAI = 'https://api.openai.com/v1/embeddings'
  GEMINI = 'https://generativelanguage.googleapis.com/v1beta/models'
  GOLDEN = File.expand_path('../golden/embedding/embedding.json', __dir__)

  def setup
    # Another file's requests may still be on record; assert_not_requested
    # must see only this test's.
    WebMock.reset!
    WebMock.disable_net_connect!
    @registry = Cosmos::Llm.model_registry
  end

  def teardown
    WebMock.reset!
    Cosmos::Llm.model_registry = @registry
    Cosmos::Llm::Instrumentation.reset!
  end

  def stub_openai(data, usage: { prompt_tokens: 3, total_tokens: 3 })
    stub_request(:post, OPENAI).to_return(status: 200, headers: JSON_HEADERS,
                                          body: { model: 'text-embedding-3-small', data: data, usage: usage }.to_json)
  end

  def openai = Cosmos::Llm.new(:openai, api_key: 'k')
end

# The Embedding IR, and batch input on every embedding protocol.
class TestEmbedding < Minitest::Test
  include EmbeddingTestHelpers

  # --- the IR ----------------------------------------------------------

  def test_golden_round_trip
    hash = JSON.parse(File.read(GOLDEN))
    embedding = E.from_h(hash)

    assert_equal hash, embedding.to_h
    assert_equal [2, 2, 4], [embedding.size, embedding.dimensions, embedding.tokens]
    assert_instance_of Cosmos::Llm::Usage, embedding.usage
  end

  def test_nil_fields_are_left_out
    embedding = E.new(vectors: [[1.0]])

    assert_equal({ 'vectors' => [[1.0]] }, embedding.to_h)
    assert_nil embedding.tokens
    assert_nil embedding.cost
    assert_predicate embedding.vectors, :frozen?
  end

  # --- batches -----------------------------------------------------------

  def test_a_batch_of_three_returns_three_vectors_in_input_order
    stub_openai([{ index: 2, embedding: [0.3] }, { index: 0, embedding: [0.1] }, { index: 1, embedding: [0.2] }])

    embedding = openai.embedding(%w[a b c], model: 'text-embedding-3-small')

    assert_equal [[0.1], [0.2], [0.3]], embedding.vectors
    assert_equal ['text-embedding-3-small', 'openai', 3], [embedding.model, embedding.provider, embedding.tokens]
    assert_requested(:post, OPENAI, body: { model: 'text-embedding-3-small', input: %w[a b c] })
  end

  def test_a_single_input_gives_a_list_of_one
    stub_openai([{ index: 0, embedding: [0.5, 0.6] }])

    embedding = openai.embedding('a', model: 'text-embedding-3-small')

    assert_equal [[0.5, 0.6]], embedding.vectors
    assert_equal [0.5, 0.6], embedding.vector
  end

  def test_the_legacy_response_reports_usage_and_converts
    stub_openai([{ index: 0, embedding: [0.5] }])

    response = openai.embed(model: 'text-embedding-3-small', input: 'a')

    assert_equal [0.5], response.embedding
    assert_equal 3, response.usage.prompt_tokens
    assert_equal [[0.5]], response.to_embedding.vectors
  end

  def test_module_level_embed
    stub_openai([{ index: 0, embedding: [0.5] }])

    assert_equal [[0.5]],
                 Cosmos::Llm.embed('a', provider: :openai, model: 'text-embedding-3-small', api_key: 'k').vectors
    assert_raises(ArgumentError) { Cosmos::Llm.embed('a', provider: :openai) }
  end

  def test_gemini_batch_goes_to_batch_embed_contents
    url = "#{GEMINI}/gemini-embedding-001:batchEmbedContents?key=k"
    stub_request(:post, url).to_return(status: 200, headers: JSON_HEADERS,
                                       body: { embeddings: [{ values: [1.0] }, { values: [2.0] }] }.to_json)

    google = Cosmos::Llm.new(:google, api_key: 'k')
    embedding = google.embedding(%w[a b], model: 'gemini-embedding-001', dimensions: 8, task_type: 'RETRIEVAL_QUERY')

    assert_equal [[1.0], [2.0]], embedding.vectors
    assert_requested(:post, url, body: { requests: %w[a b].map { |text| gemini_request(text) } })
  end

  def gemini_request(text)
    { model: 'models/gemini-embedding-001', content: { parts: [{ text: text }] },
      outputDimensionality: 8, taskType: 'RETRIEVAL_QUERY' }
  end

  def test_gemini_single_input_still_uses_embed_content
    url = "#{GEMINI}/gemini-embedding-001:embedContent?key=k"
    stub_request(:post, url).to_return(status: 200, headers: JSON_HEADERS,
                                       body: { embedding: { values: [1.0] } }.to_json)

    embedding = Cosmos::Llm.new(:google, api_key: 'k').embedding('a', model: 'models/gemini-embedding-001')

    assert_equal [[1.0]], embedding.vectors
    assert_requested(:post, url, body: { content: { parts: [{ text: 'a' }] } })
  end

  def test_gemini_rejects_an_option_it_cannot_send
    error = assert_raises(Cosmos::Llm::UnsupportedParameterError) do
      Cosmos::Llm.new(:google, api_key: 'k').embedding('a', model: 'gemini-embedding-001', encoding_format: 'float')
    end

    assert_equal 'encoding_format', error.parameter
    assert_not_requested :any, /.*/
  end

  def test_cohere_batch_dimensions_and_usage
    stub_request(:post, 'https://api.cohere.ai/v2/embed')
      .to_return(status: 200, headers: JSON_HEADERS,
                 body: { embeddings: { float: [[1.0], [2.0]] }, meta: { billed_units: { input_tokens: 2 } } }.to_json)

    embedding = Cosmos::Llm.new(:cohere, api_key: 'k').embedding(%w[a b], model: 'embed-v4.0', dimensions: 256)

    assert_equal [[[1.0], [2.0]], 2], [embedding.vectors, embedding.tokens]
    assert_requested(:post, 'https://api.cohere.ai/v2/embed',
                     body: { model: 'embed-v4.0', texts: %w[a b], input_type: 'search_document',
                             embedding_types: ['float'], output_dimension: 256 })
  end
end

# dimensions:, the capability checks made before an embedding request is
# sent, and the events an embedding call sends.
class TestEmbeddingChecks < Minitest::Test
  include EmbeddingTestHelpers

  # --- dimensions ----------------------------------------------------------

  def test_dimensions_reach_an_openai_compatible_body
    stub_openai([{ index: 0, embedding: [0.5] }])

    openai.embedding('a', model: 'text-embedding-3-small', dimensions: 256)

    assert_requested(:post, OPENAI, body: { model: 'text-embedding-3-small', input: 'a', dimensions: 256 })
  end

  def test_dimensions_raise_where_the_api_has_no_field
    error = assert_raises(Cosmos::Llm::UnsupportedParameterError) do
      Cosmos::Llm.new(:huggingface, api_key: 'k').embedding('a', model: 'bert-base-uncased', dimensions: 64)
    end

    assert_equal 'dimensions', error.parameter
    assert_match(/huggingface embed/, error.message)
    assert_not_requested :any, /.*/
  end

  def test_huggingface_batch_reads_every_vector
    stub_request(:post, 'https://api-inference.huggingface.co/models/m')
      .to_return(status: 200, headers: JSON_HEADERS, body: [[1.0], [2.0]].to_json)

    embedding = Cosmos::Llm.new(:huggingface, api_key: 'k').embedding(%w[a b], model: 'm')

    assert_equal [[1.0], [2.0]], embedding.vectors
  end

  # --- capability checks -------------------------------------------------------

  def test_embed_on_anthropic_names_the_provider_and_operation
    error = assert_raises(Cosmos::Llm::UnsupportedOperationError) do
      Cosmos::Llm.new(:anthropic, api_key: 'k').embedding('a', model: 'claude-sonnet-4-6')
    end

    assert_equal ['anthropic', :embed], [error.provider, error.operation]
    assert_match(/\Aanthropic does not support embed/, error.message)
    assert_kind_of Cosmos::Llm::InvalidRequestError, error
    assert_kind_of StandardError, error
  end

  def test_a_provider_without_the_operation_raises_the_same_error
    error = assert_raises(Cosmos::Llm::UnsupportedOperationError) do
      Cosmos::Llm.new(:isoquant, api_key: 'k').embed(model: 'm', input: 'a')
    end

    assert_equal %w[isoquant embed], [error.provider, error.operation.to_s]
  end

  def test_a_chat_model_the_registry_knows_is_refused_before_sending
    error = assert_raises(Cosmos::Llm::UnsupportedOperationError) { openai.embedding('a', model: 'gpt-4o') }

    assert_equal 'gpt-4o', error.model
    assert_match(/openai model gpt-4o does not support embed: the model registry lists it as a chat model/,
                 error.message)
    assert_not_requested :any, /.*/
  end

  def test_unknown_models_and_bare_user_entries_get_the_benefit_of_the_doubt
    Cosmos::Llm.model_registry = Cosmos::Llm::ModelRegistry.new(
      [Cosmos::Llm::ModelInfo.new(id: 'my-embedder', provider: 'openai'),
       Cosmos::Llm::ModelInfo.new(id: 'my-chat', provider: 'openai', context_window: 8192),
       Cosmos::Llm::ModelInfo.new(id: 'my-vectors', provider: 'openai', kind: 'embedding', context_window: 8192)]
    )
    stub_openai([{ index: 0, embedding: [0.5] }])

    %w[never-heard-of-it my-embedder my-vectors].each { |m| openai.embedding('a', model: m) }
    assert_raises(Cosmos::Llm::UnsupportedOperationError) { openai.embedding('a', model: 'my-chat') }
    assert_requested(:post, OPENAI, times: 3)
  end

  def test_capability_lookups
    assert Cosmos::Llm::ProviderUtilities.supports_capability?(:openai, :embeddings)
    refute Cosmos::Llm::ProviderUtilities.supports_capability?(:anthropic, :embeddings)
    refute Cosmos::Llm::ProviderUtilities.supports_capability?(:isoquant, :embeddings)

    assert Cosmos::Llm.model_info('text-embedding-3-small', provider: :openai).supports?(:embedding)
    refute Cosmos::Llm.model_info('gpt-4o', provider: :openai).supports?(:embeddings)
    refute Cosmos::Llm::Providers::OpenAI.new(api_key: 'k').embedding_model?('gpt-4o')
  end

  # --- instrumentation ------------------------------------------------------

  def test_embedding_calls_send_request_and_usage_events
    events = recording_events { openai.embedding('a', model: 'text-embedding-3-small') }

    assert_equal %w[request usage], events.map(&:name)
    assert_equal %i[embedding ok], [events.first[:operation], events.first[:status]]
    assert_equal 3, events.last[:usage].prompt_tokens
  end

  def recording_events
    Cosmos::Llm.instrumenter = Cosmos::Llm::Instrumentation::Bus.new
    events = []
    Cosmos::Llm.subscribe { |event| events << event }
    stub_openai([{ index: 0, embedding: [0.5] }])
    yield
    events
  end
end
