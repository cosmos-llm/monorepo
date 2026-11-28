# frozen_string_literal: true

require 'securerandom'
require 'cosmos/llm/backend'
require 'cosmos/llm/tool'

module Cosmos
  module Llm
    module Backend
      module Host
        # A {Host} agent over +Cosmos::Llm::Tool::Loop+: each prompt is one
        # tool-loop run, so {AcpHost} and {ProfileHost} can serve any client
        # and tools. Needs the +cosmos-llm-tool+ gem:
        # +require 'cosmos/llm/backend/host/loop_agent'+.
        #
        # - The loop's events go to the host as they are; its stop reason and
        #   usage end the prompt ({Finish}).
        # - The host's approver is the loop's +approver:+ (asked for each call
        #   whose tool requires approval), and its cancel token the loop's
        #   +cancel:+.
        # - A tool that asks a person (+Cosmos::Llm::HumanInput.ask+) cannot
        #   pause a loop, so its question goes to the host's +ask+ (sent as
        #   +input_requested+ / +input_resolved+ or +input_failed+), and the
        #   tool is run again from the top with the answer, as a +Chat+ would
        #   on resuming. +Cosmos::Llm::Tool.ask_user_tool+ works this way.
        # - Sessions live in this agent, by id, so +session/load+ (or a
        #   profile +resume_session_id+) finds one this process started. A
        #   prompt after the first gets the session's transcript first, in
        #   the {Resume.reseed_prompt} form, since each loop run starts a new
        #   history.
        #
        # @example Serve ACP on stdio
        #   agent = Cosmos::Llm::Backend::Host::LoopAgent.new(
        #     client: ->(request) { Cosmos::Llm.new(:anthropic, model: request.model || 'claude-sonnet-4-5') },
        #     tools: [read_file, write_file], system: 'You are a careful coding agent.'
        #   )
        #   Cosmos::Llm::Backend::Host.serve(:acp, agent)
        class LoopAgent
          # One conversation.
          class Session
            # @return [String]
            attr_reader :id
            # @return [String]
            attr_accessor :model
            # @return [Array<Cosmos::Llm::Message>] the user and assistant
            #   messages so far
            attr_reader :history

            # @api private
            def initialize(agent, id, request)
              @agent = agent
              @id = id
              @request = request
              @model = request.model.to_s
              @history = []
              @lock = Mutex.new
            end

            # Runs one prompt. See {Host}.
            #
            # @return [Finish]
            def prompt(blocks, events:, approver:, ask:, cancel:)
              @lock.synchronize do
                user = with_transcript(blocks)
                result = @agent.run_loop(@request.with(model: @model.empty? ? nil : @model), user,
                                         events: events, approver: approver, ask: ask, cancel: cancel)
                @history << Cosmos::Llm::Message.user(blocks)
                text = result[:text].to_s
                @history << Cosmos::Llm::Message.new(role: :assistant,
                                                     content: [Cosmos::Llm::Block::Text.new(text: text)])
                Finish.new(reason: result[:reason], usage: LoopAgent.counters(result[:usage]), text: text)
              end
            end

            private

            def with_transcript(blocks)
              return blocks if @history.empty?

              text = blocks.grep(Cosmos::Llm::Block::Text).map(&:text).join("\n")
              conversation = Conversation.new(transcript: @history)
              reseeded = Resume.reseed_prompt(conversation, text, stable: false, transcript: true).text
              [Cosmos::Llm::Block::Text.new(text: reseeded)] + blocks.grep_v(Cosmos::Llm::Block::Text)
            end
          end

          # @param client [#call, Object] a client for the loop, or a callable
          #   that builds one from the {HostRequest}
          # @param tools [Cosmos::Llm::Tool::Registry, Array]
          # @param system [String, nil]
          # @param max_steps [Integer]
          # @param loop_options [Hash] more +Tool::Loop.run+ options
          def initialize(client:, tools:, system: nil, max_steps: 10, **loop_options)
            @client = client
            @tools = tools
            @system = system
            @max_steps = max_steps
            @loop_options = loop_options
            @sessions = {}
            @lock = Mutex.new
          end

          # Starts or finds a session.
          #
          # @param request [HostRequest]
          # @return [Session]
          # @raise [NoSuchSession]
          def call(request)
            @lock.synchronize do
              if request.resume
                @sessions.fetch(request.resume) { raise NoSuchSession, "no such session: #{request.resume}" }
              else
                id = "loop-#{SecureRandom.hex(8)}"
                @sessions[id] = Session.new(self, id, request)
              end
            end
          end

          # @api private
          def run_loop(request, user, events:, approver:, ask:, cancel:)
            client = @client.respond_to?(:call) && !@client.respond_to?(:reply) ? @client.call(request) : @client
            registry = Cosmos::Llm::Tool::Loop::Run.registry_of(@tools)
            Cosmos::Llm::Tool::Loop.run(client: client, tools: registry, system: @system, user: user,
                                        max_steps: @max_steps, events: events, approver: approver, cancel: cancel,
                                        **@loop_options) do |call|
              LoopAgent.dispatch(registry, call, events, ask)
            end
          end

          # Runs a call, putting each question it asks to +ask+ and running
          # it again with the answers.
          #
          # @api private
          def self.dispatch(registry, call, events, ask)
            tool = registry.get(call.name) or raise Cosmos::Llm::Tool::ToolNotFoundError,
                                                    "No tool registered for '#{call.name}'"
            questions = []
            answers = {}
            loop do
              outcome = Cosmos::Llm::HumanInput.asking(call.id, questions: questions, answers: answers) do
                tool.call_outcome(call.input, call)
              end
              return outcome
            rescue Cosmos::Llm::InputRequiredError => e
              questions = e.requests.dup
              answers.update(e.resolved)
              answers[e.request.id] = answer(e.request, events, ask)
            end
          end

          # @api private
          def self.answer(request, events, ask)
            events << { 'type' => 'input_requested', 'request' => request.to_h }
            answer = ask.call(request)
            settled = PiRpc.from_answer(request, answer)
            events << if settled.is_a?(Cosmos::Llm::HumanInputResponse)
                        { 'type' => 'input_resolved', 'request_id' => request.id, 'response' => settled.to_h }
                      else
                        { 'type' => 'input_failed', 'request_id' => request.id, 'error' => settled.to_h }
                      end
            answer
          end

          # A +Cosmos::Llm::Usage+ as +TokenUsage+ counters.
          #
          # @api private
          def self.counters(usage)
            return nil unless usage

            %w[prompt_tokens completion_tokens total_tokens cache_read_tokens cache_write_tokens
               reasoning_tokens].to_h { |k| [k, usage.public_send(k).to_i] }
          end
        end
      end
    end
  end
end
