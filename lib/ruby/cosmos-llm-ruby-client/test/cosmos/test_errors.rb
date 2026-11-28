# frozen_string_literal: true

require 'test_helper'

# The error classes the tests below go through.
module ErrorHierarchy
  L = Cosmos::Llm

  REMOTE = [
    L::APIError, L::RateLimitError, L::AuthenticationError, L::InsufficientQuotaError, L::InvalidRequestError,
    L::ContextLengthExceededError, L::ContentFilterError, L::ResourceNotFoundError, L::ModelNotFoundError,
    L::UnsupportedParameterError, L::UnsupportedOperationError, L::ServerError, L::ServiceUnavailableError,
    L::OverloadedError, L::TimeoutError, L::NetworkError, L::ConnectionError, L::StreamingError,
    L::InvalidResponseError, L::ParseError, L::ToolCallParseError, L::ToolCallTruncatedError,
    L::InvalidToolChoiceError, L::UnsupportedAttachmentError
  ].freeze

  LOCAL = [
    L::ConfigurationError, L::UnsupportedProviderError, L::HistoryError, L::InputRequiredError,
    L::Egress::DeniedError, L::Scripted::ExhaustedError, L::Scripted::UnusedRepliesError, L::AttachmentError,
    L::CancelledError, L::ToolRoundLimitError, L::HumanInputError, L::HumanInput::ConfirmError
  ].freeze

  # Every error class and the failure category it must classify to.
  CATEGORIES = {
    L::Error => :api, L::APIError => :api, L::RateLimitError => :rate_limit,
    L::AuthenticationError => :authentication, L::InsufficientQuotaError => :insufficient_quota,
    L::InvalidRequestError => :invalid_request, L::ContextLengthExceededError => :context_length,
    L::ContentFilterError => :content_filtered, L::ResourceNotFoundError => :resource_not_found,
    L::ModelNotFoundError => :model_not_found, L::UnsupportedParameterError => :invalid_request,
    L::UnsupportedOperationError => :invalid_request, L::ServerError => :server,
    L::ServiceUnavailableError => :server, L::OverloadedError => :server, L::TimeoutError => :timeout,
    L::NetworkError => :network, L::ConnectionError => :network, L::StreamingError => :streaming,
    L::InvalidResponseError => :invalid_response, L::ParseError => :invalid_response,
    L::ToolCallParseError => :invalid_response, L::ToolCallTruncatedError => :invalid_response,
    L::LocalError => :unknown, L::ConfigurationError => :configuration,
    L::UnsupportedProviderError => :configuration, L::HistoryError => :invalid_request,
    L::InputRequiredError => :unknown, L::Egress::DeniedError => :configuration,
    L::Scripted::ExhaustedError => :configuration, L::Scripted::UnusedRepliesError => :configuration,
    L::UnsupportedAttachmentError => :invalid_request, L::AttachmentError => :invalid_request,
    L::CancelledError => :cancelled, L::InvalidToolChoiceError => :invalid_request,
    L::ToolRoundLimitError => :limit_reached, L::HumanInputError => :unknown,
    L::HumanInput::ConfirmError => :unknown
  }.freeze

  RETRYABLE = [L::RateLimitError, L::ServerError, L::ServiceUnavailableError, L::OverloadedError, L::TimeoutError,
               L::NetworkError, L::ConnectionError].freeze
end

# The error hierarchy: two roots, the names that must keep working, and
# agreement with the failure classifier.
class TestErrors < Minitest::Test
  include ErrorHierarchy

  def test_provider_errors_are_errors_and_local_ones_are_not
    REMOTE.each { |k| assert_operator k, :<, L::Error, k.name }
    LOCAL.each do |k|
      assert_operator k, :<, L::LocalError, k.name
      refute_operator k, :<, L::Error, k.name
    end
    (REMOTE + LOCAL).each { |k| assert_operator k, :<, L::AnyError, k.name }
  end

  def test_rescue_error_does_not_catch_a_configuration_error
    caught = begin
      begin
        raise L::ConfigurationError, 'no key'
      rescue L::Error
        :remote
      end
    rescue L::AnyError
      :any
    end

    assert_equal :any, caught
  end

  def test_old_names_keep_their_old_ancestry_where_callers_rescue_it
    assert_operator L::ResourceNotFoundError, :<, L::InvalidRequestError
    assert_operator L::ModelNotFoundError, :<, L::ResourceNotFoundError
    assert_operator L::UnsupportedParameterError, :<, L::InvalidRequestError
    assert_operator L::ConnectionError, :<, L::NetworkError
    assert_operator L::ParseError, :<, L::InvalidResponseError
    assert_operator L::OverloadedError, :<, L::ServerError
  end

  def test_unsupported_operation_is_a_standard_error_now
    error = L::UnsupportedOperationError.new(provider: :anthropic, operation: :embed)

    assert_kind_of StandardError, error
    refute_kind_of NotImplementedError, error
    assert_equal ['anthropic', :embed], [error.provider, error.operation]
  end

  # The hierarchy and the classifier must agree: each class's own
  # category, and the category of every class the refinement table can
  # pick.
  def test_each_class_classifies_to_its_category
    CATEGORIES.each do |klass, category|
      error = klass.allocate
      assert_equal category, Cosmos::Llm::Failure.error_category(error), klass.name
      assert_equal category, error.failure_category, klass.name
    end
    Cosmos::Llm::Failure::CATEGORY_CLASSES.each do |category, name|
      assert_equal category, Cosmos::Llm::Failure.error_category(L.const_get(name).allocate), name
    end
  end

  def test_every_error_class_is_listed
    defined = ObjectSpace.each_object(Class).select do |k|
      k.name&.start_with?('Cosmos::Llm::') && k <= L::AnyError && !k.name.include?('::Test')
    end

    assert_empty defined.map(&:name).sort - CATEGORIES.keys.map(&:name)
  end

  def test_retryable_follows_the_class
    RETRYABLE.each { |k| assert k.allocate.retryable?, k.name }
    (CATEGORIES.keys - RETRYABLE).each { |k| refute k.allocate.retryable?, k.name }
  end

  def test_an_error_carries_status_provider_and_retry_after
    error = L::RateLimitError.new('429 Error: slow down', status: 429, provider: :openai, code: 'rate_limit_exceeded',
                                                          provider_message: 'slow down', retry_after: 1.5)

    assert_equal [429, 'openai', 'rate_limit_exceeded', 1500], [error.status, error.provider, error.code,
                                                                error.retry_after_ms]
    assert_equal 1500, Cosmos::Llm::Failure.retry_after_ms(error)
    assert_equal({ 'error' => 'Cosmos::Llm::RateLimitError', 'variant' => 'rate_limit', 'category' => 'rate_limit',
                   'message' => '429 Error: slow down', 'status' => 429, 'provider' => 'openai',
                   'code' => 'rate_limit_exceeded', 'retry_after' => 1.5 }, error.to_h)
  end

  def test_a_bare_error_keeps_its_message_and_has_no_fields
    error = L::APIError.new('API error')

    assert_equal 'API error', error.message
    assert_nil error.status
    assert_nil error.provider
    assert_nil error.retry_after_ms
  end

  def test_error_detail_round_trips
    detail = L::ErrorDetail.new(status: 400, code: 'context_length_exceeded', message: 'too long')

    assert_equal({ 'status' => 400, 'code' => 'context_length_exceeded', 'message' => 'too long' }, detail.to_h)
    assert_equal detail, L::ErrorDetail.from_h(detail.to_h)
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
