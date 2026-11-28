# frozen_string_literal: true

module Cosmos
  module Llm
    class Agent
      # Raised when a subagent stops in a way its caller cannot carry on
      # from: it waits on a task, makes calls nobody can run, or nests too
      # deep.
      class SubagentError < LocalError; end

      # Runs an {Agent} class as a tool: a subagent ({Agent.to_tool}).
      #
      # Each call starts the agent on a fresh chat with the call's +task+
      # and returns the text of its last answer. The parent's history gets
      # that text and nothing else.
      #
      # **Usage** of the subagent's requests is reported to the chat running
      # the tool ({InheritedUsage}), tagged with the agent's name, so the
      # parent's {Chat#usage} includes it and {Chat#inherited_usage} shows
      # it apart.
      #
      # **Events** the subagent sends carry its own +chat_id+ and, in their
      # context, +parent_chat_id+, +root_chat_id+, +parent_call_id+ and
      # +subagent+, so a trace can be drawn as a tree.
      #
      # **Waiting.** When the subagent stops for an approval or a question,
      # the question is asked again of the parent's person, as a question of
      # the tool call ({HumanInput.ask}): an approval becomes a choice of
      # +allow+, +allow_always+, +deny+ or +abort+, anything else keeps its
      # kind and schema. The subagent's chat is kept in that question's
      # +detail+, so the parent's transcript holds everything: a parent
      # {Chat} waits ({Chat#pending_questions}), can be saved and restored,
      # and once answered runs the call again, which picks the subagent up
      # where it stopped, gives it the answer and lets it carry on. Where
      # nothing can wait (+Tool::Loop.run+, a direct +call+), the question
      # raises {InputRequiredError}, which ends a loop run with
      # +:awaiting_input+ ({Tool::LoopQuestions}). A subagent waiting on a
      # task raises {SubagentError}.
      #
      # @api private
      class SubagentTool
        # What an approval question of the subagent can be answered with.
        APPROVAL_WORDS = %w[allow allow_always deny abort].freeze

        # Fiber-local nesting depth of running subagents.
        DEPTH_KEY = :cosmos_llm_subagent_depth
        # A subagent run as one of several concurrent tool calls keeps its
        # parent's depth on the worker thread.
        ToolPool.carry(DEPTH_KEY)

        # How many subagents deep a call may run by default.
        MAX_DEPTH = 3

        # The tool for +agent_class+, with +bound+ inputs fixed.
        #
        # @param agent_class [Class] an {Agent} subclass
        # @param bound [Hash] inputs given now; the rest are parameters
        # @param max_depth [Integer] subagents this one may sit under
        # @return [Tool::Definition]
        def self.build(agent_class, bound, max_depth:)
          runner = new(agent_class, bound, max_depth)
          inputs = runner.model_inputs
          description = runner.description
          Tool::Definition.new(agent_class.agent_name) do
            description(description)
            parameter :task, type: :string, required: true,
                             description: 'Everything the agent needs to do the work, written to stand alone'
            inputs.each { |input| parameter input, type: :string, required: true, description: "The agent's #{input}" }
            execute { |params, call| runner.call(params, call) }
          end
        end

        # @return [Array<Symbol>] the inputs the model supplies
        attr_reader :model_inputs

        # @param agent_class [Class]
        # @param bound [Hash]
        # @param max_depth [Integer]
        def initialize(agent_class, bound, max_depth)
          @agent_class = agent_class
          @name = agent_class.agent_name
          @bound = bound.transform_keys(&:to_sym)
          @max_depth = max_depth
          if agent_class.inputs.include?(:task)
            raise ArgumentError, "#{@name} has an input named task, which its tool takes for the brief"
          end

          unknown = @bound.keys - agent_class.inputs
          raise ArgumentError, "#{@name} has no input #{unknown.first}" unless unknown.empty?

          @model_inputs = agent_class.inputs - @bound.keys
        end

        # @return [String]
        def description
          text = @agent_class.description
          text.is_a?(String) && !text.empty? ? text : "Hands a task to the #{@name} agent, which reports back."
        end

        # Runs (or picks up) the subagent for one call.
        #
        # @param params [Hash] +task+ and the model's inputs
        # @param call [Object, nil] the call being answered
        # @return [String] the subagent's last answer
        def call(params, call)
          params = params.transform_keys(&:to_sym)
          nested do
            Instrumentation.with_context(**trace_context(call)) do
              agent = nil
              begin
                agent, start = pick_up(params)
                start.call
                finish(agent)
              ensure
                InheritedUsage.report(agent.usage, source: @name) if agent
              end
            end
          end
        end

        private

        def nested
          depth = Thread.current[DEPTH_KEY].to_i
          raise SubagentError, "#{@name}: subagents nest deeper than #{@max_depth}" if depth >= @max_depth

          Thread.current[DEPTH_KEY] = depth + 1
          yield
        ensure
          Thread.current[DEPTH_KEY] = depth
        end

        def trace_context(call)
          context = Instrumentation.context
          parent = context['chat_id']
          { parent_chat_id: parent, root_chat_id: context['root_chat_id'] || parent,
            parent_call_id: call.respond_to?(:id) ? call.id : nil, subagent: @name }.compact
        end

        # The agent and how to start it: a fresh one asked the task, or the
        # one the last question recorded, given that question's answer. The
        # usage a restored agent carries is zeroed: what it spent before was
        # reported then.
        def pick_up(params)
          inputs = @bound.merge(params.slice(*@model_inputs))
          recorded = HumanInput.recorded.select { |q| q.detail.is_a?(Hash) && q.detail['subagent'] == @name }
          if recorded.empty?
            agent = @agent_class.new(**inputs)
            return [agent, -> { agent.ask(params.fetch(:task)) }]
          end

          answers = recorded.map { |question| ask_again(question) }
          detail = recorded.last.detail
          agent = @agent_class.new(**inputs, state: detail['chat'].merge('usage' => {}).except('inherited_usage'))
          [agent, -> { answer(agent, HumanInputRequest.from_h(detail['question']), answers.last) }]
        end

        # Puts each question the agent stops on to the parent's person
        # (raising until it is answered), until the agent has answered.
        def finish(agent)
          while (question = agent.pending_questions.first)
            answer(agent, question, ask_parent(agent, question))
          end
          answer_of(agent)
        end

        # Gives the agent the person's answer to its +question+ (nil:
        # declined), and lets it carry on: it completes once nothing else is
        # pending, and otherwise runs what the answers so far allow.
        def answer(agent, question, value)
          value.nil? ? agent.decline(question.id) : agent.answer(question.id, value)
          agent.pending_questions.empty? ? agent.complete : agent.run_tools
        end

        def answer_of(agent)
          case agent.phase
          when :waiting
            raise SubagentError, "#{@name} waits on a task (call #{agent.pending_tasks.keys.join(', ')}); " \
                                 'an agent used as a tool has to finish within its call'
          when :tool_calls
            raise SubagentError,
                  "#{@name} called tools it cannot run: #{agent.pending_tool_calls.map(&:name).join(', ')}"
          when :aborted then Tool::Outcome.error('error' => "#{@name} was aborted by the user")
          when :halted then agent.messages.reverse_each.find { |m| m.meta[ChatInput::TURN_END] }&.text.to_s
          else agent.messages.reverse_each.find { |m| m.role == :assistant }&.text.to_s
          end
        end

        # Puts a subagent's question to the parent's person, with the
        # subagent's chat in the detail. The key is the subagent's own
        # (its call id for an approval), so the parent's answer cache
        # answers only what the subagent would take as the same question.
        def ask_parent(agent, question)
          detail = { 'subagent' => @name, 'question' => question.to_h, 'chat' => agent.to_h }
          prompt = "#{@name}: #{question.prompt}"
          key = "subagent:#{@name}:#{question.approval? ? question.id : question.cache_key}"
          return HumanInput.ask(prompt, choices: APPROVAL_WORDS, key: key, detail: detail) if question.approval?

          ask_like(question.kind, prompt, question.schema, key: key, detail: detail)
        end

        # Asks a recorded question again, to read its answer.
        def ask_again(question)
          ask_like(question.kind, question.prompt, question.schema, key: question.key, detail: question.detail)
        end

        def ask_like(kind, prompt, schema, **)
          case kind
          when :choice then HumanInput.ask(prompt, choices: schema['enum'], **)
          when :confirmation then HumanInput.ask(prompt, confirm: true, **)
          else HumanInput.ask(prompt, schema: schema, **)
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
