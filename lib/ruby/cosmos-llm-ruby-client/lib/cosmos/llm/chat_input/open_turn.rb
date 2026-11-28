# frozen_string_literal: true

require 'json'
require 'cosmos/llm/approval'
require 'cosmos/llm/human_input'

module Cosmos
  module Llm
    module ChatInput
      # Where a message keeps the state of its calls.
      CALL_STATE = :call_state

      # The trailing assistant turn of a history: the message that made the
      # calls, its index, and the calls that have no result yet. Read from
      # the messages alone, so a restored chat finds the same turn.
      #
      # @api private
      OpenTurn = Data.define(:index, :message, :calls) do
        # @param messages [Array<Message>]
        # @return [OpenTurn, nil] nil when the history does not end in an
        #   assistant message followed only by tool results
        def self.of(messages)
          index = messages.rindex { |m| m.role == :assistant }
          return nil unless index

          rest = messages.drop(index + 1)
          return nil unless rest.all?(&:tool_result?)

          answered = rest.flat_map { |m| m.tool_results.map(&:tool_use_id) }
          open_at(messages[index], index, answered)
        end

        # @api private
        def self.open_at(message, index, answered)
          new(index: index, message: message, calls: message.tool_calls.reject { |call| answered.include?(call.id) })
        end

        # Every scope a recorded +allow_always+ granted, anywhere in +messages+.
        #
        # @param messages [Array<Message>]
        # @return [Array<ApprovalScope>]
        def self.grants(messages)
          messages.flat_map do |msg|
            (msg.meta[CALL_STATE] || {}).values.filter_map do |state|
              decision = CallState.decision(state)
              decision.scope if decision&.type == :allow_always
            end
          end
        end

        # @param call_id [String]
        # @return [Hash] the recorded state of a call (string keys)
        def state(call_id) = (message.meta[CALL_STATE] || {})[call_id] || {}

        # The history with this turn's message replaced by one whose state
        # for +call_id+ the block changed.
        #
        # @param messages [Array<Message>]
        # @param call_id [String]
        # @yield [Hash] the call's state, to change in place
        # @return [Array<Message>]
        def update(messages, call_id)
          all_state = JSON.parse(JSON.generate(message.meta[CALL_STATE] || {}))
          yield(all_state[call_id] ||= {})
          updated = message.with(meta: message.meta.merge(CALL_STATE => all_state))
          messages.each_with_index.map { |m, i| i == index ? updated : m }
        end
      end

      # Reading one call's recorded state: +decision+ (a {Decision}),
      # +questions+ (every {HumanInputRequest} it asked, in order),
      # +answers+ ({UserAnswer}s by question id) and +task+ (a {ToolTask}).
      #
      # @api private
      module CallState
        module_function

        # @return [Decision, nil]
        def decision(state) = state['decision'] && Decision.from_h(state['decision'])

        # @return [Array<HumanInputRequest>]
        def questions(state) = Array(state['questions']).map { |q| HumanInputRequest.from_h(q) }

        # @return [Hash{String=>UserAnswer}]
        def answers(state) = (state['answers'] || {}).transform_values { |a| UserAnswer.from_h(a) }

        # @return [ToolTask, nil]
        def task(state) = state['task'] && ToolTask.from_h(state['task'])

        # The question the call asked last, when it has no answer yet.
        #
        # @return [HumanInputRequest, nil]
        def unanswered(state)
          last = Array(state['questions']).last
          return nil if last.nil? || (state['answers'] || {}).key?(last['id'])

          HumanInputRequest.from_h(last)
        end

        # Records the questions a call has asked; answers to a question that
        # was since replaced by another are dropped.
        #
        # @param state [Hash] changed in place
        # @param requests [Array<HumanInputRequest>]
        # @return [void]
        def record_questions(state, requests)
          old = questions(state)
          kept = requests.each_with_index.filter_map { |q, i| q.id if old[i]&.same_question?(q) }
          state['questions'] = requests.map(&:to_h)
          state['answers'] = (state['answers'] || {}).slice(*kept)
        end
      end

      # Decides whether an open call may run: the recorded decision, the
      # chat's policy, a remembered approval, or the tool's own setting.
      #
      # A call whose tool says its approval is single-use
      # (+approval_single_use?(input)+, such as a sandbox escalation) is
      # stricter: the policy can deny it but not allow it, no remembered
      # approval covers it, and an approval is bound to the
      # {ApprovalRequest#digest} it was given for ({#changed_since_approval?}).
      #
      # @api private
      Gate = Struct.new(:handlers, :policy, :grants) do
        # @return [Decision, nil] nil while the call waits for a person
        def decision(call, state)
          CallState.decision(state) || policy_decision(call)
        end

        # Whether approvals of +call+ are single-use.
        #
        # @return [Boolean]
        def single_use?(call)
          handler = handlers[call.name.to_s]
          handler.respond_to?(:approval_single_use?) && handler.approval_single_use?(call.input || {}) ? true : false
        end

        # The request digest an approval of a single-use call is bound to,
        # or nil for any other call or decision.
        #
        # @return [String, nil]
        # @raise [ArgumentError] for +allow_always+ on a single-use call
        def binding(call, decision)
          return nil unless single_use?(call)
          if decision.type == :allow_always
            raise ArgumentError, "the approval of #{call.name} call #{call.id} is single-use and cannot be remembered"
          end

          decision.allowed? ? request(call).digest : nil
        end

        # Whether +call+ was approved as a single-use call but its request
        # (input, preview, hints) is not the one approved: checked again
        # just before it runs.
        #
        # @return [Boolean]
        def changed_since_approval?(call, state)
          return false unless single_use?(call) && CallState.decision(state)&.allowed?

          state['approved'] != request(call).digest
        end

        # @return [ApprovalRequest]
        def request(call)
          handler = handlers[call.name.to_s]
          input = call.input || {}
          ApprovalRequest.new(call_id: call.id, tool: call.name, input: input,
                              preview: handler.respond_to?(:approval_preview) ? handler.approval_preview(input) : nil,
                              hints: handler.respond_to?(:approval_hints) ? handler.approval_hints(input) : nil)
        end

        private

        def policy_decision(call)
          verdict = policy&.call(request(call))
          return single_use_decision(call, verdict) if single_use?(call)
          return verdict if verdict.is_a?(Decision)
          return Decision.allow unless ask?(verdict, call) && !granted?(call)

          nil
        end

        # A policy may refuse a single-use call, never allow it; a person
        # decides whenever it needs approval.
        def single_use_decision(call, verdict)
          return verdict if verdict.is_a?(Decision) && !verdict.allowed?

          [true, :ask].include?(verdict) || required?(call) ? nil : Decision.allow
        end

        def ask?(verdict, call)
          return true if [true, :ask].include?(verdict)
          return false if [false, :allow].include?(verdict)

          required?(call)
        end

        def required?(call)
          handler = handlers[call.name.to_s]
          handler.respond_to?(:approval_required?) && handler.approval_required?(call.input || {}, call) ? true : false
        end

        def granted?(call)
          hints = request(call).hints
          grants.any? { |scope| scope.covers?(call.name, call.input, hints) }
        end
      end
    end
  end
end
