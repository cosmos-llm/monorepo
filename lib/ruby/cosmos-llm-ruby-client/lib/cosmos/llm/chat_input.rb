# frozen_string_literal: true

require 'json'
require 'cosmos/llm/approval'
require 'cosmos/llm/human_input'
require 'cosmos/llm/chat_input/open_turn'
require 'cosmos/llm/chat_input/running'
require 'cosmos/llm/chat_input/answers'

module Cosmos
  module Llm
    # Approvals, questions and long-running tool calls for a {Chat}: the
    # person in the loop.
    #
    # A tool call the chat can run may have to wait:
    #
    # - for an **approval**, when the tool requires one (a +Tool::Definition+
    #   with +requires_approval+, or any handler whose
    #   +approval_required?(input, call)+ is true) or the chat's
    #   {#with_approval_policy} says to ask;
    # - for an **answer**, when the tool asked with {HumanInput.ask}
    #   (+Tool.ask+). The call runs again from the top once it is answered;
    # - for a **task**, when the tool returned a {ToolTask}. Each
    #   {Chat#complete} hands it to the tool's +resume+ once, until that
    #   returns a result.
    #
    # A question is settled without the person when it can be
    # ({#with_human_input}): from an earlier answer to the same question
    # (its +key+ and schema digest) in its +scope+, found in the transcript
    # or a shared answer cache; with its default when nobody can be asked;
    # or by its +on_timeout+ once +timeout_ms+ has passed since it was
    # asked. Timeouts are checked by the chat's clock whenever it looks at
    # the open calls, so a host calls {Chat#complete} again after
    # {#input_deadline_ms}.
    #
    # Calls that need nothing run; the chat then stops, {#waiting?} is true
    # and {#pending_questions} lists what it waits on. {#approve},
    # {#decline}, {#answer} and {#decide} record the person's word, and the
    # next {Chat#complete} (or {ChatLoop#run_tools}, {ChatLoop#step})
    # carries on. Adding a user message while calls are open raises.
    #
    # **Nothing is kept in memory.** The waiting state is derived from the
    # transcript: the open calls are those of the last assistant message that
    # have no result yet ({OpenTurn}), and what each one waits on is in that
    # message's +meta[:call_state]+ ({CallState}: decisions, questions and
    # answers, the task), which {ChatState} saves with the message. A chat
    # saved while waiting and restored in another process ({Chat.from_h})
    # waits on the same things; approve and complete there, and the tool
    # runs once. Approvals given with +remember: true+ are recorded the same
    # way, so they hold for the rest of the transcript. The state is never
    # sent to a provider.
    #
    # @example
    #   chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o').with_tools(DeleteFile)
    #   chat.ask('Remove build/')
    #   chat.waiting?                        # => true
    #   question = chat.pending_questions.first
    #   question.kind                        # => :approval
    #   saved = chat.to_json                 # ...later, anywhere:
    #   chat = Cosmos::Llm::Chat.from_h(JSON.parse(saved)).with_tools(DeleteFile)
    #   chat.approve(question.id, remember: true)
    #   chat.complete                        # runs the call, then asks the model
    module ChatInput
      include Running
      include Answers

      # A tool result answering +call+, with +turn_end+ in its +meta+ when
      # given.
      #
      # @param call [Block::ToolUse]
      # @param content [String, Array<Block>]
      # @param is_error [Boolean]
      # @param turn_end [String, nil] {HALTED} or {TURN_ABORTED}
      # @return [Message]
      def self.tool_result(call, content, is_error: false, turn_end: nil)
        message = Message.tool_result(call.id, content, is_error: is_error, name: call.name.to_s)
        turn_end ? message.with(meta: message.meta.merge(TURN_END => turn_end)) : message
      end

      # Sets the chat's approval policy, consulted for every call the chat
      # would run, before the tool's own setting. It gets the
      # {ApprovalRequest} and returns:
      #
      # - a {Decision}: applied without asking (a +deny+ is how a budget or
      #   a read-only mode refuses a call);
      # - +true+ or +:ask+: ask, unless a remembered approval covers the call;
      # - +false+ or +:allow+: run it;
      # - +nil+: leave it to the tool.
      #
      # It is called whenever the chat checks a call, so keep it free of
      # side effects. Pass nil to remove it.
      #
      # @param policy [#call, nil]
      # @yield [ApprovalRequest] instead of +policy+
      # @return [self]
      def with_approval_policy(policy = nil, &block)
        @approval_policy = policy || block
        self
      end

      # Whether an open call waits on a person or a task.
      #
      # @return [Boolean]
      def waiting? = !pending_questions.empty? || !pending_tasks.empty?

      # What the chat would do next, from the transcript:
      #
      # - +:waiting+: calls wait on a person or a task ({#waiting?});
      # - +:tool_calls+: the reply makes calls the chat has no handler
      #   for; answer them with {Chat#add_tool_result};
      # - +:ready+: {Chat#complete} has work to do (calls to run, or a
      #   message to answer);
      # - +:idle+: the model has answered, a tool halted, or the turn was
      #   aborted or cancelled.
      #
      # {ChatLoop#phase} says the same in more detail.
      #
      # @return [Symbol]
      def status
        case phase
        when :needs_generate then :ready
        when :complete, :halted, :aborted, :cancelled then :idle
        else
          return :waiting if waiting?

          uncapped_open_calls.all? { |call| tool_handlers.key?(call.name.to_s) } ? :ready : :tool_calls
        end
      end

      # The questions the chat waits on, in call order: an approval
      # ({HumanInputRequest.from_approval}, kind +:approval+, id = the call
      # id) for each call that needs one, and the unanswered question of
      # each call that asked, unless something settles it now (the answer
      # cache, its timeout).
      #
      # @return [Array<HumanInputRequest>]
      def pending_questions
        gate = input_gate
        resolver = input_resolver
        each_open_call.filter_map do |call, state|
          next waiting_question(state, resolver) if CallState.unanswered(state)

          HumanInputRequest.from_approval(gate.request(call)) unless gate.decision(call, state)
        end
      end

      # The approvals the chat waits on.
      #
      # @return [Array<ApprovalRequest>]
      def pending_approvals = pending_questions.filter_map(&:approval_request)

      # The tasks open calls wait on, by call id.
      #
      # @return [Hash{String=>ToolTask}]
      def pending_tasks
        each_open_call.each_with_object({}) do |(call, state), tasks|
          task = CallState.task(state)
          tasks[call.id] = task if task && !waiting_question(state)
        end
      end

      # Approves a call waiting for approval. With +remember: true+, later
      # calls to the same tool in this transcript run without asking
      # ({Decision.allow_always} with {ApprovalScope.tool}).
      #
      # @param id [String, HumanInputRequest, ApprovalRequest] the call id
      # @param remember [Boolean]
      # @return [self]
      def approve(id, remember: false)
        call = find_open_call(call_id_of(id))
        decide(call.id, remember ? Decision.allow_always(ApprovalScope.tool(call.name)) : Decision.allow)
      end

      # Declines a pending approval (the call does not run; the model gets
      # the reason as an error result) or a question (+ask+ returns nil when
      # the call runs again).
      #
      # @param id [String, HumanInputRequest, ApprovalRequest]
      # @param reason [String, nil] words the model can act on
      # @return [self]
      def decline(id, reason: nil)
        id = question_id_of(id)
        open_call?(id) ? decide(id, Decision.deny(reason)) : record_answer(id, UserAnswer.declined(reason))
      end

      # Answers a pending question. The value is checked against the
      # question's schema, and kept in the shared answer cache when there is
      # one ({#with_human_input}). An approval question takes +"allow"+,
      # +"allow_always"+, +"deny"+ or +"abort"+.
      #
      # @param id [String, HumanInputRequest]
      # @param value [Object]
      # @return [self]
      # @raise [ArgumentError] for a question the chat does not wait on, or
      #   an answer the schema rejects
      def answer(id, value)
        id = question_id_of(id)
        return decide_by_word(id, value.to_s) if open_call?(id)

        record_answer(id, value)
      end

      # Records a {Decision} for an open call. The first decision stands: a
      # second one for the same call is ignored.
      #
      # When the tool says the call's approval is single-use (a sandbox
      # escalation), an approval is recorded with the digest of the request
      # it approves ({ApprovalRequest#digest}, in +state["approved"]+). Just
      # before the call runs the request is built again; if the input or
      # the preview changed, the call is refused instead of run. Such an
      # approval cannot be remembered.
      #
      # @param call_id [String]
      # @param decision [Decision, Hash]
      # @return [self]
      # @raise [ArgumentError] when no open call has that id, or for
      #   +allow_always+ on a single-use call
      def decide(call_id, decision)
        decision = Decision.from_h(decision) if decision.is_a?(Hash)
        call = find_open_call(call_id_of(call_id))
        bound = input_gate.binding(call, decision)
        update_call_state(call.id) do |state|
          next if state['decision']

          state['decision'] = decision.to_h
          state['approved'] = bound if bound
        end
      end

      private

      def open_calls = OpenTurn.of(messages)&.calls || []

      def input_gate = Gate.new(tool_handlers, @approval_policy, OpenTurn.grants(messages))

      # Open calls the chat has handlers for, with their recorded state.
      # Calls past the call cap are left out.
      def each_open_call
        turn = OpenTurn.of(messages)
        return [] unless turn

        handlers = tool_handlers
        (turn.calls - capped_calls(turn)).select { |call| handlers.key?(call.name.to_s) }
                                         .map { |call| [call, turn.state(call.id)] }
      end

      def open_call?(id) = open_calls.any? { |call| call.id == id }

      def find_open_call(call_id)
        open_calls.find { |call| call.id == call_id } || raise(ArgumentError, "no open tool call #{call_id.inspect}")
      end

      def call_id_of(id)
        case id
        when ApprovalRequest then id.call_id
        when HumanInputRequest then id.call_id || id.id
        else id.to_s
        end
      end

      def question_id_of(id) = id.is_a?(HumanInputRequest) ? id.id : call_id_of(id)

      def decide_by_word(call_id, word)
        case word
        when 'allow', 'allow_always' then approve(call_id, remember: word == 'allow_always')
        when 'deny', 'abort' then decide(call_id, Decision.new(type: word))
        else raise ArgumentError, "an approval takes allow, allow_always, deny or abort, not #{word.inspect}"
        end
      end

      def update_call_state(call_id, &)
        @state = @state.with(messages: OpenTurn.of(messages).update(messages, call_id, &))
        self
      end
    end
  end
end
