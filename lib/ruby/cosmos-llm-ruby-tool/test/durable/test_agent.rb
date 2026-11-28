# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    # The Agent class macros: settings, lazy values, inheritance,
    # delegation, callbacks and rescue_from.
    class TestAgent < Minitest::Test
      include Cosmos::Llm::TestHelper

      # Looks up an order for a customer.
      class LookupOrder < Tool::Base
        description 'Finds an order'
        string :order, required: true

        def initialize(customer = 'anyone')
          @customer = customer
          super()
        end

        def execute(order:) = "order #{order} for #{@customer}: shipped"
      end

      # A parent agent.
      class BaseAgent < Agent
        provider :openai
        model 'gpt-4o'
        instructions 'You are terse.'
        temperature 0.1
        params user: 'base'
      end

      # A child that changes some settings.
      class ChildAgent < BaseAgent
        instructions 'You are chatty.'
        params metadata: 'child'
        tools LookupOrder
      end

      # An agent with inputs and lazy settings.
      class SupportAgent < Agent
        inputs :customer
        model 'gpt-4o', provider: :openai
        instructions { "You help #{customer}." }
        tools { [LookupOrder.new(customer)] }
        max_steps 4
      end

      def teardown
        clear_replies
        super
      end

      def test_a_subclass_does_not_change_its_parent
        assert_equal 'You are terse.', BaseAgent.instructions
        assert_nil BaseAgent.tools
        assert_equal({ 'user' => 'base' }, BaseAgent.params)
        assert_equal({ 'user' => 'base', 'metadata' => 'child' }, ChildAgent.params)
        assert_equal 'gpt-4o', ChildAgent.model
        assert_equal %w[base_agent child_agent], [BaseAgent.agent_name, ChildAgent.agent_name]

        parent = BaseAgent.new
        child = ChildAgent.new

        assert_equal ['You are terse.', []], [parent.settings.instructions, parent.tools]
        assert_equal ['You are chatty.', ['lookup_order']], [child.settings.instructions, child.tools.map do |t|
          t['name']
        end]
        assert_in_delta 0.1, child.settings.temperature
      end

      def test_a_new_input_on_a_child_is_not_the_parents
        child = Class.new(SupportAgent) do
          agent_name 'vip'
          inputs :tier
        end

        assert_equal %i[customer tier], child.inputs
        assert_equal %i[customer], SupportAgent.inputs
      end

      def test_lazy_settings_see_the_inputs
        stub_replies(tool_call(:lookup_order, order: 'R-1'), 'Shipped.')
        agent = SupportAgent.new(customer: 'Ann')

        assert_equal 'You help Ann.', agent.settings.instructions
        assert_equal 4, agent.max_steps
        assert_equal 'Shipped.', agent.ask('Where is R-1?').text
        assert_equal 'order R-1 for Ann: shipped', agent.messages[2].text
        assert_equal 'You help Ann.', scripted_replies.requests.first.messages.first.text
      end

      def test_inputs_are_checked
        assert_raises(ArgumentError) { SupportAgent.new }
        assert_raises(ArgumentError) { SupportAgent.new(customer: 'a', extra: 1) }
        assert_raises(ArgumentError) { Class.new(Agent) { inputs :chat } }
      end

      def test_the_chat_api_passes_through_and_chains
        stub_replies('Hi.', 'Again.')
        agent = BaseAgent.new

        assert_same agent, agent.with_temperature(0.5)
        assert_equal 'Hi.', agent.ask('hello').text
        assert_equal 2, agent.messages.size
        assert_predicate agent, :complete?
        assert_respond_to agent, :pending_questions
        assert_equal agent.chat.to_h, agent.to_h
      end

      def test_a_saved_agent_continues_with_its_settings
        stub_replies('One.', 'Two.')
        agent = SupportAgent.new(customer: 'Ann')
        agent.ask('first')
        restored = SupportAgent.new(customer: 'Ann', state: JSON.parse(agent.to_json))

        assert_equal 'Two.', restored.ask('second').text
        assert_equal agent.id, restored.id
        assert_equal 4, restored.messages.size
        assert_equal 'You help Ann.', scripted_replies.requests.last.messages.first.text
      end

      def test_request_settings_reach_the_chat
        agent = Class.new(Agent) do
          agent_name 'shaped'
          model 'claude-sonnet-4-6', provider: :anthropic
          schema({ type: 'object', properties: { city: { type: 'string' } } }, name: 'city')
          thinking effort: :high
          caching ttl: '1h'
          max_tokens 900
          stop ['END']
        end.new

        settings = agent.settings

        assert_equal ['city', :high, '1h', 900, ['END']],
                     [settings.schema.name, settings.thinking.effort, settings.caching.ttl, settings.max_tokens,
                      settings.stop]
        assert_equal :anthropic, agent.provider
      end

      def test_rescue_from_covers_the_verbs
        klass = Class.new(BaseAgent) do
          agent_name 'calm'
          rescue_from(RateLimitError) { |e| "busy: #{e.class.name.split('::').last}" }
        end
        stub_replies(error(RateLimitError), error(RateLimitError), error(RateLimitError), error(RateLimitError))

        assert_equal 'busy: RateLimitError', klass.new(client: Cosmos::Llm.new(:openai, max_retries: 0)).ask('hi')
      end

      def test_rescue_from_through_a_method
        klass = Class.new(BaseAgent) do
          agent_name 'calm'
          rescue_from HistoryError, with: :refused

          def refused(error) = "refused #{error.kind}"
        end
        stub_replies(tool_call(:anything))
        agent = klass.new.with_tools({ 'name' => 'anything', 'description' => 'x',
                                       'input_schema' => { 'type' => 'object' } })
        agent.ask('go')

        assert_equal 'refused dangling_tool_use', agent.ask('again')
      end

      def test_tool_call_callbacks
        seen = []
        klass = Class.new(SupportAgent) do
          agent_name 'watched'
          before_tool_call { |call| seen << [:before, call.name, customer] }
          after_tool_call(if: lambda { |call|
            call.name.to_s == 'lookup_order'
          }) { |_call, result| seen << [:after, result.text] }
          around_tool_call(unless: :quiet?) do |call, run|
            seen << [:around, call.name]
            run.call
          end
          define_method(:quiet?) { |_call| false }
        end
        stub_replies(tool_call(:lookup_order, order: '7'), 'ok')
        klass.new(customer: 'Bo').ask('where?')

        assert_equal [[:before, 'lookup_order', 'Bo'], [:around, 'lookup_order'],
                      [:after, 'order 7 for Bo: shipped']], seen
      end

      def test_an_around_callback_can_replace_the_result
        klass = Class.new(SupportAgent) do
          agent_name 'stubbed'
          around_tool_call { |_call, _run| 'cached result' }
        end
        stub_replies(tool_call(:lookup_order, order: '7'), 'ok')
        agent = klass.new(customer: 'Bo')
        agent.ask('where?')

        assert_equal 'cached result', agent.messages[2].text
      end

      def test_approval_mode_applies
        deploy = Tool.define(:deploy, register: false) do
          effect :mutating
          requires_approval
          execute { 'deployed' }
        end
        klass = Class.new(BaseAgent) do
          agent_name 'reader'
          tools deploy
          approval_policy mode: :read_only
        end
        stub_replies(tool_call(:deploy), 'ok')
        agent = klass.new
        agent.ask('deploy')

        assert_match(/read-only/, agent.messages[2].text)
      end

      def test_tool_names_come_from_the_registry
        registry = Tool::Registry.new
        registry.register(LookupOrder)
        klass = Class.new(BaseAgent) do
          agent_name 'named'
          tool_registry registry
          tools :lookup_order
        end

        assert_equal(['lookup_order'], klass.new.tools.map { |t| t['name'] })
        assert_raises(ArgumentError) { Class.new(BaseAgent) { agent_name('x') && tools(:nope) }.new }
      end

      def test_skills_without_the_preset_gem_raise
        skip 'the preset gem is loaded' if defined?(Tool::Preset)

        klass = Class.new(BaseAgent) do
          agent_name 'skilled'
          skills Object.new
        end

        assert_raises(ConfigurationError) { klass.new }
      end

      def test_configure_runs_last_with_the_chat
        klass = Class.new(BaseAgent) do
          agent_name 'configured'
          configure { |chat| chat.with_extra_instructions(:note, "for #{agent_name}") }
        end

        assert_equal "You are terse.\n\nfor configured", klass.new.system_prompt
      end
    end

    # An agent as data: AgentSpec, loaded from files, and the same agent as
    # a class.
    class TestAgentSpec < Minitest::Test
      include Cosmos::Llm::TestHelper

      LookupOrder = TestAgent::LookupOrder

      # Search docs.
      class SearchDocs < Tool::Base
        description 'Searches the docs'
        effect :read_only
        string :query, required: true

        def execute(query:) = "docs about #{query}"
      end

      # The agent written as a class.
      class Explorer < Agent
        description 'Read-only search'
        model 'gpt-4o', provider: :openai
        instructions 'Search, never edit.'
        tools SearchDocs
        max_steps 5
        temperature 0.2
        approval_policy mode: :read_only
      end

      JSON_SPEC = {
        'name' => 'explorer', 'description' => 'Read-only search', 'tools' => ['search_docs'], 'model' => 'gpt-4o',
        'max-steps' => 5, 'instructions' => 'Search, never edit.', 'mode' => 'read-only', 'provider' => 'openai',
        'temperature' => 0.2
      }.freeze

      MARKDOWN = <<~MD
        ---
        name: explorer
        description: Read-only search
        tools: [search_docs]
        model: gpt-4o
        provider: openai
        max-steps: 5
        mode: read_only
        temperature: 0.2
        ---
        Search, never edit.
      MD

      def teardown
        clear_replies
        super
      end

      def available = [SearchDocs, LookupOrder]

      def write(dir, name, text) = File.join(dir, name).tap { |path| File.write(path, text) }

      def test_the_rust_golden_round_trips
        golden = JSON.parse(File.read(File.join(RustCrate::RUST_DIR,
                                                'cosmos-llm-agent-core/tests/golden/agent_spec.json')))

        golden.each { |entry| assert_equal entry, AgentSpec.from_h(entry).to_h }
        assert_equal :read_only, AgentSpec.from_h(golden[1]).mode
        assert_equal 30, AgentSpec.from_h(golden[2]).max_steps
      end

      def test_the_class_as_data
        spec = Explorer.to_spec

        assert_equal ['explorer', ['search_docs'], 'Search, never edit.', :read_only, :openai, 0.2],
                     [spec.name, spec.tools, spec.prompt, spec.mode, spec.provider, spec.temperature]
        assert_equal spec, AgentSpec.from_h(JSON.parse(spec.to_json))
        assert_equal spec, AgentSpec.from_h(JSON_SPEC)
      end

      def test_a_lazy_or_behaviour_setting_is_not_data
        error = assert_raises(ArgumentError) { TestAgent::SupportAgent.to_spec }
        assert_match(/instructions is a block/, error.message)
        with_hook = Class.new(Explorer) do
          agent_name 'hooked'
          before_request { |_body| nil }
        end
        assert_raises(ArgumentError) { with_hook.to_spec }
      end

      def test_json_and_markdown_files_load_to_the_same_spec
        Dir.mktmpdir do |dir|
          json = AgentSpec.load(write(dir, 'explorer.json', JSON.generate(JSON_SPEC)))
          markdown = AgentSpec.load(write(dir, 'explorer.md', MARKDOWN))

          assert_equal [Explorer.to_spec], json
          assert_equal "Search, never edit.\n", markdown.first.prompt
          assert_equal Explorer.to_spec.with(prompt: "Search, never edit.\n"), markdown.first
        end
      end

      def test_a_file_agent_behaves_like_the_class
        Dir.mktmpdir do |dir|
          loaded = Agent.load(write(dir, 'explorer.json', JSON.generate(JSON_SPEC)), tools: available)
          runs = [Explorer, loaded].map do |klass|
            stub_replies(tool_call(:search_docs, query: 'config'), 'It is in config.rb.') do
              agent = klass.new
              [agent.ask('Where is config parsed?').text, agent.messages.map(&:text),
               scripted_replies.requests.map { |r| JSON.generate(r.to_h).gsub(/call_\h{24}/, 'ID') }, agent.max_steps]
            end
          end

          assert_equal runs.first, runs.last
          assert_equal Explorer.to_spec, loaded.to_spec
        end
      end

      def test_a_list_file_and_load_all
        Dir.mktmpdir do |dir|
          orders = { 'name' => 'orders', 'tools' => 'lookup_order', 'prompt' => 'Orders.' }
          path = write(dir, 'team.json', JSON.generate('agents' => [JSON_SPEC, orders]))
          agents = Agent.load_all(path, tools: available)

          assert_equal %w[explorer orders], agents.keys
          assert_equal(['lookup_order'], agents['orders'].new(client: Cosmos::Llm.new(:openai, api_key: 'k'))
                                                         .tools.map { |t| t['name'] })
          assert_raises(ArgumentError) { Agent.load(path, tools: available) }
        end
      end

      def test_a_spec_without_tools_gets_every_tool_given
        klass = Agent.from_spec({ 'name' => 'all', 'provider' => 'openai' }, tools: available)

        assert_equal(%w[search_docs lookup_order], klass.new.tools.map { |t| t['name'] })
      end

      def test_an_unknown_tool_name_raises
        error = assert_raises(ArgumentError) do
          Agent.from_spec({ 'name' => 'x', 'tools' => %w[search_docs Delete] }, tools: available)
        end

        assert_match(/no tool named Delete/, error.message)
        assert Agent.from_spec({ 'name' => 'x', 'tools' => %w[SEARCH_DOCS] }, tools: available)
      end

      def test_a_base_class_brings_behaviour_to_a_file_agent
        base = Class.new(Agent) do
          agent_name 'base'
          configure { |chat| chat.with_extra_instructions(:footer, 'Cite files.') }
        end
        klass = base.from_spec(JSON_SPEC, tools: available)

        assert_operator klass, :<, base
        assert_equal "Search, never edit.\n\nCite files.", klass.new.system_prompt
      end

      def test_bad_files
        Dir.mktmpdir do |dir|
          assert_raises(ArgumentError) { AgentSpec.load(write(dir, 'a.trongo', '{}')) }
          assert_raises(ArgumentError) { AgentSpec.load(write(dir, 'a.yml', '')) }
          assert_raises(ArgumentError) { AgentSpec.load(write(dir, 'a.json', '[{"prompt": "x"}, {"prompt": "y"}]')) }
          assert_raises(ArgumentError) { AgentSpec.from_h('mode' => 'sometimes') }
        end
      end

      def test_the_front_matter_reader
        fields, body = AgentSpec::Frontmatter.parse(<<~MD)
          ---
          # a comment
          name: "quoted"
          tools:
            - read
            - grep
          max-turns: 7
          hidden: false
          ---

          Body.
        MD

        assert_equal({ 'name' => 'quoted', 'tools' => %w[read grep], 'max_turns' => 7, 'hidden' => false }, fields)
        assert_equal "Body.\n", body
        assert_equal 7, AgentSpec.from_h(fields).max_steps
        assert_equal [{}, 'no front matter'], AgentSpec::Frontmatter.parse('no front matter')
      end

      def test_ruby_only_fields_round_trip
        spec = AgentSpec.from_h('name' => 'x', 'thinking' => 'high', 'schema' => { 'type' => 'object' },
                                'caching' => { 'ttl' => '1h' }, 'params' => { 'user' => 'u' }, 'inputs' => 'a, b')

        assert_equal spec, AgentSpec.from_h(JSON.parse(spec.to_json))
        assert_equal [:high, '1h', %i[a b]], [spec.thinking.effort, spec.caching.ttl, spec.inputs]
      end
    end
  end
end
