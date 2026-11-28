# frozen_string_literal: true

require_relative 'test_helper'

# The pure decisions detection makes, and the approval bridge.
class TestDetection < Minitest::Test
  B = Cosmos::Llm::Backend
  R = B::Probe::Result

  def exited(code, output) = R.exited(code, output, '')

  def test_reject_check_needs_the_flag_named_without_an_unknown_option
    flag = '--thinking-display'
    known = exited(1, "error: option '--thinking-display <mode>' argument '__cosmos_capability_probe__' is invalid")
    assert B::Detection.accepts_flag?(known, flag)
    refute B::Detection.accepts_flag?(exited(1, "error: unknown option '--thinking-display'"), flag)
    refute B::Detection.accepts_flag?(exited(2, "error: unexpected argument '--thinking-display' found"), flag)
    refute B::Detection.accepts_flag?(exited(0, '--thinking-display'), flag)
    refute B::Detection.accepts_flag?(exited(1, 'something else broke'), flag)
    refute B::Detection.accepts_flag?(R.timed_out, flag)
  end

  def test_auth_classification
    missing = ['not logged in']
    assert_equal :ok, B::Detection.classify_auth(exited(0, 'ok'), missing)
    assert_equal :missing, B::Detection.classify_auth(exited(0, 'Not logged in'), missing)
    assert_equal :missing, B::Detection.classify_auth(exited(1, ''), missing)
    assert_equal :unknown, B::Detection.classify_auth(R.timed_out, missing)
  end

  def test_json_models_skip_hidden_and_duplicates
    m = B::Detector.parse_models('[{"slug":"a"},{"id":"a"},{"slug":"h","visibility":"hidden"},"b"]', :json)
    assert_equal %w[a b], m.map(&:id)
    assert_empty B::Detector.parse_models('not json', :json)
    m = B::Detector.parse_models('{"models":[{"slug":"gpt-5","display_name":"GPT-5"}]}', :json)
    assert_equal 'GPT-5', m[0].label
    assert_equal 'anthropic/sonnet',
                 B::Detector.parse_models("anthropic/sonnet  (default)\nopenai/gpt-5\n", :lines)[0].id
  end

  def test_approval_requests_and_decisions_use_the_approval_layer
    event = { 'type' => 'tool_call_ready', 'call_id' => 'c1', 'name' => 'bash', 'input' => { 'command' => 'ls' } }
    req = B::Approvals.request_for_event(event)
    assert_instance_of Cosmos::Llm::ApprovalRequest, req
    assert_equal 'bash', req.tool

    assert_equal :deny, B::Approvals.decide(nil, req).type
    assert_equal :allow, B::Approvals.decide(->(_) { :allow }, req).type
    assert_equal :deny, B::Approvals.decide(->(_) { :ask }, req).type
    always = Cosmos::Llm::Decision.allow_always(req.tool_scope)
    assert_same always, B::Approvals.decide(->(_) { always }, req)

    requested, resolved = B::Approvals.events(req, Cosmos::Llm::Decision.deny('no'))
    assert_equal 'approval_requested', requested['type']
    decision = { 'type' => 'deny', 'reason' => 'no' }
    assert_equal({ 'type' => 'approval_resolved', 'call_id' => 'c1', 'decision' => decision },
                 resolved)
  end
end
