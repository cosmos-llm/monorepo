# frozen_string_literal: true

require 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'

module Cosmos
  module Llm
    module Tool
      # The approval settings on Definition and Base.
      class TestApprovalSettings < Minitest::Test
        # A class tool that always asks.
        class Purge < Base
          description 'Purges a cache'
          effect :mutating
          string :name, required: true
          requires_approval
          preview { |input| { 'cache' => input['name'] } }
          hints { |input| { paths: ["/var/cache/#{input['name']}"] } }

          def execute(name:) = "purged #{name}"
        end

        def test_definitions_never_ask_by_default
          tool = Tool.define(:noop, register: false) { execute { 'ok' } }

          assert_equal :never, tool.approval
          refute tool.approval_required?
        end

        def test_a_block_decides_per_call
          tool = Tool.define(:rm, register: false) do
            approval { |input| input['path'].start_with?('/') }
            execute { 'ok' }
          end

          assert tool.approval_required?({ 'path' => '/etc' })
          refute tool.approval_required?({ 'path' => 'tmp' })
        end

        def test_class_macros_reach_the_instance_and_the_class
          assert Purge.new.approval_required?
          assert Purge.approval_required?({ 'name' => 'x' })
          assert_equal({ 'cache' => 'x' }, Purge.approval_preview({ 'name' => 'x' }))
        end

        def test_hints_come_from_the_effect_and_the_hints_block
          hints = Purge.approval_hints({ 'name' => 'x' })

          assert_equal [false, true, ['/var/cache/x']], [hints.read_only, hints.destructive, hints.paths]
        end

        def test_an_unknown_approval_setting_raises
          assert_raises(ArgumentError) { Tool.define(:x, register: false) { approval :sometimes } }
        end

        def test_ask_outside_a_chat_raises
          tool = Tool.define(:q, register: false) { execute { Tool.ask('Sure?', confirm: true) } }

          assert_raises(InputRequiredError) { tool.call }
          assert_raises(InputRequiredError) { tool.call_outcome }
        end

        def test_rescue_from_does_not_catch_a_question
          tool = Tool.define(:q, register: false) do
            rescue_from(StandardError) { 'rescued' }
            execute { Tool.ask('Name?') }
          end

          assert_raises(InputRequiredError) { tool.call_outcome }
        end
      end

      # Class tools in a Chat: approvals, questions and tasks across a reload.
      class TestApprovalsInChat < Minitest::Test
        include Cosmos::Llm::TestHelper

        # A tool that needs approval and counts its runs.
        class Deploy < Base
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

        # A tool that asks which environment, then acts.
        class Release < Base
          description 'Releases a version'
          string :version, required: true

          def execute(version:)
            env = ask('Which environment?', choices: %w[staging production])
            env ? "released #{version} to #{env}" : 'not released'
          end
        end

        # A tool that finishes later.
        class Build < Base
          description 'Builds an artifact'

          def execute = Task.new(message: 'queued', data: { 'job' => 7 })

          def resume(task) = "built job #{task.data['job']}"
        end

        def setup = Deploy.runs = 0

        def teardown
          clear_replies
          super
        end

        def new_chat(*tools) = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o', api_key: 'k').with_tools(*tools)

        def reload(chat, *tools)
          Cosmos::Llm::Chat.from_h(JSON.parse(chat.to_json), api_key: 'k').with_tools(*tools)
        end

        def test_an_approved_call_runs_once_after_a_reload
          stub_replies(tool_call(:deploy, service: 'api'), 'Deployed.')
          chat = new_chat(Deploy).tap { |c| c.ask('deploy api') }
          chat = reload(chat, Deploy)
          chat.approve(chat.pending_questions.first)

          assert_equal ['Deployed.', 1], [chat.complete.text, Deploy.runs]
        end

        def test_a_question_from_ask_is_answered_after_a_reload
          stub_replies(tool_call(:release, version: '1.2'), 'Released.')
          chat = new_chat(Release).tap { |c| c.ask('release 1.2') }
          chat = reload(chat, Release).answer(chat.pending_questions.first.id, 'staging')

          assert_equal 'Released.', chat.complete.text
          assert_equal 'released 1.2 to staging', chat.messages[2].text
        end

        def test_a_task_resumes_through_the_class_resume_method
          stub_replies(tool_call(:build), 'Built.')
          chat = new_chat(Build).tap { |c| c.ask('build it') }

          assert_equal 'queued', chat.pending_tasks.values.first.message
          chat = reload(chat, Build)

          assert_equal ['Built.', 'built job 7'], [chat.complete.text, chat.messages[2].text]
        end

        def test_an_approval_policy_by_mode
          stub_replies(tool_call(:deploy, service: 'api'), 'ok')
          chat = new_chat(Deploy).with_approval_policy(ApprovalPolicy.new(mode: :read_only))

          assert_equal 'ok', chat.ask('deploy').text
          assert_match(/read-only/, chat.messages[2].text)
        end
      end

      # The approver of Loop.run.
      class TestLoopApprovals < Minitest::Test
        include Cosmos::Llm::TestHelper

        Deploy = TestApprovalsInChat::Deploy
        Release = TestApprovalsInChat::Release

        def setup = Deploy.runs = 0

        def run_loop(tools, **)
          Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'), tools: tools, user: 'go', **)
        end

        def result_text(result, index = 2) = result[:messages][index].text

        def test_without_an_approver_a_call_that_needs_one_is_denied
          result = stub_replies(tool_call(:deploy, service: 'api'), 'ok') { run_loop([Deploy]) }

          assert_equal 0, Deploy.runs
          assert_includes result_text(result), LoopApprovals::NO_APPROVER
        end

        def test_allow_always_is_remembered_for_the_run
          asked = 0
          approver = lambda do |req|
            asked += 1
            Decision.allow_always(ApprovalScope.tool(req.tool))
          end
          stub_replies(tool_call(:deploy, service: 'a'), tool_call(:deploy, service: 'b'), 'ok') do
            run_loop([Deploy], approver: approver)
          end

          assert_equal [1, 2], [asked, Deploy.runs]
        end

        def test_abort_ends_the_run
          abort = ->(_) { Decision.abort }
          result = stub_replies(tool_call(:deploy, service: 'a')) { run_loop([Deploy], approver: abort) }

          assert_equal [:aborted, 0], [result[:reason], Deploy.runs]
        end

        def test_a_policy_that_asks_denies_in_a_run
          stub_replies(tool_call(:deploy, service: 'a'), 'ok') do
            run_loop([Deploy], approver: ApprovalPolicy.new(mode: :ask))
          end

          assert_equal 0, Deploy.runs
        end

        def test_a_question_in_a_run_stops_it_awaiting_input
          result = stub_replies(tool_call(:release, version: '1')) { run_loop([Release]) }

          assert_equal [:awaiting_input, 'Which environment?'], [result[:reason], result[:pending_input].prompt]
          assert_match(/stopped to wait for the answer/, result_text(result))
          assert result[:messages][2].tool_results.first.is_error
        end
      end
    end
  end
end
