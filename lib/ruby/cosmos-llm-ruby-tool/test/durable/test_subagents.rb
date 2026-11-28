# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    # An agent used as a tool: results, usage rolled up, nested events, and
    # a subagent's questions reaching the parent's person.
    class TestSubagents < Minitest::Test
      include Cosmos::Llm::TestHelper

      # Searches a workspace.
      class Search < Tool::Base
        description 'Searches the docs'
        string :query, required: true

        def initialize(workspace = 'docs')
          @workspace = workspace
          super()
        end

        def execute(query:) = "#{@workspace}: #{query} is in config.rb"
      end

      # A tool that needs approval and counts its runs.
      class Deploy < Tool::Base
        description 'Deploys a service'
        string :service, required: true
        requires_approval

        class << self
          attr_accessor :runs
        end

        def execute(service:)
          self.class.runs += 1
          "deployed #{service}"
        end
      end

      # A tool that never finishes.
      class Build < Tool::Base
        description 'Builds'

        def execute = Tool::Task.new(message: 'queued')
      end

      # The subagent.
      class ResearchAgent < Agent
        description 'Researches a question in the docs and reports back'
        inputs :workspace
        model 'gpt-4o', provider: :openai
        instructions 'Research, then answer in one line.'
        tools { [Search.new(workspace)] }
      end

      # A subagent that deploys.
      class OpsAgent < Agent
        model 'gpt-4o', provider: :openai
        instructions 'You run deployments.'
        tools Deploy
      end

      # The parent.
      class Lead < Agent
        inputs :workspace
        model 'gpt-4o', provider: :openai
        instructions 'You lead.'
        tools { [ResearchAgent.to_tool(workspace: workspace), OpsAgent] }
      end

      def setup = Deploy.runs = 0

      def teardown
        clear_replies
        super
      end

      def spent(prompt, completion) = usage(prompt_tokens: prompt, completion_tokens: completion)

      def test_the_tool_takes_the_task_and_unbound_inputs
        bound = ResearchAgent.to_tool(workspace: 'ws').to_anthropic_schema
        open = ResearchAgent.to_tool.to_anthropic_schema

        assert_equal 'research_agent', bound[:name]
        assert_equal 'Researches a question in the docs and reports back', bound[:description]
        assert_equal %w[task], bound[:input_schema][:required]
        assert_equal %w[task workspace], open[:input_schema][:required]
        assert_raises(ArgumentError) { ResearchAgent.to_tool(nope: 1) }
        assert_raises(ArgumentError) { Class.new(Agent) { agent_name('t') && inputs(:task) }.to_tool }
      end

      def test_the_parent_gets_the_answer_and_the_usage
        stub_replies(reply(tool_call(:research_agent, task: 'Where is config parsed?'), usage: spent(100, 10)),
                     reply(tool_call(:search, query: 'config'), usage: spent(20, 5)),
                     reply('In config.rb.', usage: spent(30, 6)),
                     reply('It is parsed in config.rb.', usage: spent(150, 12)))
        lead = Lead.new(workspace: 'ws')

        assert_equal 'It is parsed in config.rb.', lead.ask('Find the config parser').text
        assert_equal ['Find the config parser', '', 'In config.rb.', 'It is parsed in config.rb.'],
                     lead.messages.map(&:text)
        assert_equal [300, 33], [lead.usage.prompt_tokens, lead.usage.completion_tokens]
        assert_equal [50, 11], [lead.inherited_usage.prompt_tokens, lead.inherited_usage.completion_tokens]
        assert_equal ['research_agent'], lead.inherited_usage_by_source.keys
        assert_equal [250, 22], [lead.own_usage.prompt_tokens, lead.own_usage.completion_tokens]
        assert_equal 'ws: config is in config.rb',
                     scripted_replies.requests[2].messages.last.content.first.content.first.text
      end

      def test_the_rolled_up_usage_is_saved_with_the_chat
        stub_replies(tool_call(:research_agent, task: 'x'), reply('found', usage: spent(7, 3)), 'done')
        lead = Lead.new(workspace: 'ws').tap { |a| a.ask('go') }
        restored = Lead.new(workspace: 'ws', state: JSON.parse(lead.to_json))

        assert_equal lead.inherited_usage_by_source, restored.inherited_usage_by_source
        assert_equal 7, restored.inherited_usage.prompt_tokens
      end

      def test_the_subagent_events_carry_the_parent
        events = []
        handle = Cosmos::Llm.subscribe('request') { |event| events << event.context }
        stub_replies(tool_call(:research_agent, task: 'x'), 'found', 'done')
        lead = Lead.new(workspace: 'ws')
        lead.ask('go')
        Cosmos::Llm.unsubscribe(handle)

        parent, child, last = events

        assert_equal lead.id, parent['chat_id']
        assert_equal [lead.id, lead.id, 'research_agent'],
                     [child['parent_chat_id'], child['root_chat_id'], child['subagent']]
        refute_equal lead.id, child['chat_id']
        assert_equal lead.messages[1].tool_calls.first.id, child['parent_call_id']
        assert_nil last['subagent']
      end

      def test_an_approval_the_subagent_needs_waits_in_the_parent
        stub_replies(reply(tool_call(:ops_agent, task: 'Deploy api'), usage: spent(10, 1)),
                     reply(tool_call(:deploy, service: 'api'), usage: spent(20, 2)),
                     reply('Deployed api.', usage: spent(30, 3)),
                     reply('All done.', usage: spent(40, 4)))
        lead = Lead.new(workspace: 'ws')
        lead.ask('Ship it')

        assert_predicate lead, :waiting?
        question = lead.pending_questions.first

        assert_equal ['ops_agent: Allow deploy?', :choice], [question.prompt, question.kind]
        assert_equal Agent::SubagentTool::APPROVAL_WORDS, question.schema['enum']
        assert_equal 0, Deploy.runs

        lead = Lead.new(workspace: 'ws', state: JSON.parse(lead.to_json))
        lead.answer(question.id, 'allow')

        assert_equal 'All done.', lead.complete.text
        assert_equal ['deployed api', 1], [scripted_replies.requests[2].messages.last.text, Deploy.runs]
        assert_equal 'Deployed api.', lead.messages[2].text
        assert_equal [100, 10], [lead.usage.prompt_tokens, lead.usage.completion_tokens]
        assert_equal [50, 5], [lead.inherited_usage.prompt_tokens, lead.inherited_usage.completion_tokens]
      end

      def test_a_denied_approval_reaches_the_subagent
        stub_replies(tool_call(:ops_agent, task: 'Deploy api'), tool_call(:deploy, service: 'api'),
                     'Could not deploy.', 'It was refused.')
        lead = Lead.new(workspace: 'ws').tap { |a| a.ask('Ship it') }
        lead.answer(lead.pending_questions.first.id, 'deny')

        assert_equal 'It was refused.', lead.complete.text
        assert_equal 0, Deploy.runs
        assert_match(/Denied by the user/, scripted_replies.requests[2].messages.last.text)
        assert_equal 'Could not deploy.', lead.messages[2].text
      end

      def test_two_approvals_in_turn
        stub_replies(tool_call(:ops_agent, task: 'Deploy both'),
                     reply(tool_call(:deploy, service: 'a'), tool_call(:deploy, service: 'b')),
                     'Both deployed.', 'Done.')
        lead = Lead.new(workspace: 'ws').tap { |a| a.ask('Ship') }
        first = lead.pending_questions.first
        lead.answer(first.id, 'allow')
        lead.complete
        second = lead.pending_questions.first

        refute_equal first.id, second.id
        assert_equal 1, Deploy.runs
        lead = Lead.new(workspace: 'ws', state: JSON.parse(lead.to_json))
        lead.answer(second.id, 'allow')

        assert_equal ['Done.', 2], [lead.complete.text, Deploy.runs]
        assert_equal 'Both deployed.', lead.messages[2].text
      end

      def test_a_subagent_question_keeps_its_kind
        asker = Class.new(Agent) do
          agent_name 'asker'
          model 'gpt-4o', provider: :openai
          tools(Tool.define(:pick, register: false) { execute { "picked #{Tool.ask('Which?', choices: %w[a b])}" } })
        end
        stub_replies(tool_call(:asker, task: 'pick one'), tool_call(:pick), 'I picked b.', 'b it is')
        chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'k').with_tools(asker)
        chat.ask('choose')
        question = chat.pending_questions.first

        assert_equal ['asker: Which?', :choice, %w[a b]], [question.prompt, question.kind, question.schema['enum']]
        chat.answer(question.id, 'b')

        assert_equal 'b it is', chat.complete.text
        assert_equal 'I picked b.', chat.messages[2].text
      end

      def test_where_nothing_can_wait_the_approval_raises
        stub_replies(tool_call(:deploy, service: 'api'))

        error = assert_raises(InputRequiredError) { OpsAgent.call(task: 'Deploy api') }
        assert_match(/ops_agent: Allow deploy\?/, error.message)
      end

      def test_in_a_loop_the_waiting_subagent_stops_the_run_awaiting_input
        stub_replies(tool_call(:ops_agent, task: 'Deploy api'), tool_call(:deploy, service: 'api'))
        result = Tool::Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [OpsAgent], user: 'go')

        assert_equal [:awaiting_input, 'ops_agent: Allow deploy?'], [result[:reason], result[:pending_input].prompt]
        assert_match(/ops_agent: Allow deploy\?.*stopped to wait/m, result[:messages][2].text)
        assert_equal 0, Deploy.runs
      end

      def test_loop_usage_includes_the_subagent
        stub_replies(reply(tool_call(:research_agent, task: 'x', workspace: 'ws'), usage: spent(10, 1)),
                     reply('found', usage: spent(5, 2)), reply('done', usage: spent(10, 1)))
        result = Tool::Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [ResearchAgent], user: 'go')

        assert_equal [25, 4], [result[:usage].prompt_tokens, result[:usage].completion_tokens]
        assert_equal 5, result[:chat].inherited_usage.prompt_tokens
      end

      def test_loop_ledger_keeps_the_subagent_apart
        stub_replies(reply(tool_call(:research_agent, task: 'x', workspace: 'ws'), usage: spent(10, 1)),
                     reply('found', usage: spent(5, 2)), reply('done', usage: spent(10, 1)))
        ledger = Tool::Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: [ResearchAgent],
                                user: 'go')[:ledger]

        inherited = ledger.requests.select(&:inherited)
        assert_equal 1, inherited.size
        assert_match %r{/research_agent\z}, inherited.first.request_id
        assert_equal [20, 5, 25],
                     [ledger.total.prompt_tokens, ledger.inherited_usage.prompt_tokens,
                      ledger.total_with_inherited.prompt_tokens]
        assert ledger.reconciles
      end

      def test_a_subagent_waiting_on_a_task_is_an_error
        builder = Class.new(Agent) do
          agent_name 'builder'
          model 'gpt-4o', provider: :openai
          tools Build
        end
        stub_replies(tool_call(:builder, task: 'build'), tool_call(:build), 'ok')
        chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'k').with_tools(builder)

        assert_equal 'ok', chat.ask('go').text
        assert_match(/builder waits on a task/, chat.messages[2].text)
        assert chat.messages[2].content.first.is_error
      end

      def test_nesting_is_capped
        recursive = Class.new(Agent) do
          agent_name 'deep'
          model 'gpt-4o', provider: :openai
        end
        recursive.tools { [recursive.to_tool(max_depth: 1)] }
        stub_replies(tool_call(:deep, task: 'a'), tool_call(:deep, task: 'b'), 'inner', 'outer')
        agent = recursive.new
        agent.ask('go')

        assert_equal 'outer', agent.messages.last.text
        assert_match(/nest deeper than 1/, scripted_replies.requests[2].messages.last.text)
      end

      def test_agents_go_where_tools_go
        registry = Tool::Registry.new
        registry.register(ResearchAgent)
        spec_agent = Agent.from_spec({ 'name' => 'boss', 'provider' => 'openai', 'tools' => ['ops_agent'] },
                                     tools: [OpsAgent])

        assert_equal(['research_agent'], registry.all.map { |t| t.name.to_s })
        assert_equal(['ops_agent'], spec_agent.new.tools.map { |t| t['name'] })
      end
    end
  end
end
