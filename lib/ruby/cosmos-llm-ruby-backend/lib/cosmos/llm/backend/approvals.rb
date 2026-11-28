# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # The bridge between a foreign agent's approval requests and our
      # approval layer ({Cosmos::Llm::ApprovalRequest},
      # {Cosmos::Llm::Decision}).
      #
      # Only a backend whose spec says +approvals: routed+ asks us anything,
      # and it asks over its protocol (ACP, +-1128+; the Codex app-server,
      # +-1129+). Those drivers build the request with {.request} and answer
      # with the {Decision} {.decide} returns, so a foreign call is judged by
      # the same approver, and logged with the same +approval_requested+ /
      # +approval_resolved+ events, as one of our own. The CLI stream formats
      # never ask: under +:supervised+ such a backend is refused for a tool
      # turn ({Planner.check_posture}), and under +:unattended+ it decides
      # for itself.
      module Approvals
        # What a call answers when the run has no approver.
        NO_APPROVER = 'This call needs approval, and this run has no one to ask.'

        module_function

        # The request for a call a backend wants to run.
        #
        # @param call_id [String]
        # @param tool [String] our canonical name for the tool
        # @param input [Hash]
        # @param preview [Object, nil] the backend's own summary (a command, a diff)
        # @param hints [Cosmos::Llm::ToolHints, Hash, nil]
        # @return [Cosmos::Llm::ApprovalRequest]
        def request(call_id:, tool:, input: {}, preview: nil, hints: nil)
          Cosmos::Llm::ApprovalRequest.new(call_id: call_id, tool: tool, input: input || {}, preview: preview,
                                           hints: hints || Cosmos::Llm::ToolHints.new)
        end

        # The request for a +tool_call_ready+ event (the {AgentEvent} shape).
        #
        # @param event [Hash]
        # @return [Cosmos::Llm::ApprovalRequest]
        def request_for_event(event)
          event = event.transform_keys(&:to_s)
          request(call_id: event.fetch('call_id'), tool: event.fetch('name'), input: event['input'] || {})
        end

        # Asks +approver+ and reads its answer the way the tool loop does: a
        # {Decision} as it is, +false+ / +:allow+ to run the call, anything
        # else ("a person must decide", which a headless run cannot do) as a
        # deny. With no approver the call is denied.
        #
        # @param approver [#call, nil]
        # @param request [Cosmos::Llm::ApprovalRequest]
        # @return [Cosmos::Llm::Decision]
        def decide(approver, request)
          return Cosmos::Llm::Decision.deny(NO_APPROVER) unless approver

          answer = approver.call(request)
          return answer if answer.is_a?(Cosmos::Llm::Decision)

          [false, :allow].include?(answer) ? Cosmos::Llm::Decision.allow : Cosmos::Llm::Decision.deny(NO_APPROVER)
        end

        # The two events a decision adds to a run's log, in the
        # {AgentEvent} shape.
        #
        # @param request [Cosmos::Llm::ApprovalRequest]
        # @param decision [Cosmos::Llm::Decision]
        # @return [Array<Hash>]
        def events(request, decision)
          [{ 'type' => 'approval_requested', 'request' => request.to_h },
           { 'type' => 'approval_resolved', 'call_id' => request.call_id, 'decision' => decision.to_h }]
        end
      end
    end
  end
end
