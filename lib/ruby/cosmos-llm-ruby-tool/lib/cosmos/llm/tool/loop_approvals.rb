# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      # The approval gate of one {Loop.run}, mirroring the Rust
      # +AgentLoop::with_approver+: an +approver+ is asked about each call
      # whose tool requires approval, synchronously. It answers as a
      # +Chat+'s approval policy does: a {Decision}, +false+ / +:allow+ to
      # run the call, or +true+ / +:ask+ / +nil+ for "a person must decide",
      # which a run cannot do, so the call is denied. An {ApprovalPolicy}
      # works here and in a +Chat+.
      #
      # With no approver, a call that needs approval is denied. Grants from
      # +allow_always+ last for the run, except for a call whose approval is
      # single-use ({Approvals#single_use_approval}): no grant covers it,
      # the approver is asked every time, and an +allow_always+ answer for
      # it raises +ArgumentError+.
      #
      # @example
      #   approver = ->(req) { req.hints.destructive ? Decision.deny('read-only run') : :allow }
      #   Loop.run(client: client, tools: tools, user: msg, approver: approver)
      class LoopApprovals
        # What a call that needed approval answers when the run has no approver.
        NO_APPROVER = 'This call needs approval, and this run has no one to ask.'

        # @param approver [#call, nil]
        # @param registry [Registry]
        def initialize(approver, registry)
          @approver = approver
          @registry = registry
          @grants = []
        end

        # @param call [Loop::ToolCall]
        # @return [Decision]
        def decide(call)
          tool = @registry.get(call.name)
          return Decision.allow unless tool.respond_to?(:approval_required?) && tool.approval_required?(call.input,
                                                                                                        call)

          request = request_for(tool, call)
          single_use = tool.respond_to?(:approval_single_use?) && tool.approval_single_use?(call.input)
          return Decision.allow if !single_use && granted?(call, request)
          return Decision.deny(NO_APPROVER) unless @approver

          decision = coerce(@approver.call(request))
          return remember(decision) unless single_use
          raise ArgumentError, "the approval of #{call.name} call #{call.id} is single-use" if
            decision.type == :allow_always

          decision
        end

        private

        def granted?(call, request)
          @grants.any? { |scope| scope.covers?(call.name, call.input, request.hints) }
        end

        def request_for(tool, call)
          ApprovalRequest.new(call_id: call.id, tool: call.name, input: call.input,
                              preview: tool.approval_preview(call.input), hints: tool.approval_hints(call.input))
        end

        def coerce(answer)
          return answer if answer.is_a?(Decision)

          [false, :allow].include?(answer) ? Decision.allow : Decision.deny(NO_APPROVER)
        end

        def remember(decision)
          @grants << decision.scope if decision.type == :allow_always
          decision
        end
      end
    end
  end
end
