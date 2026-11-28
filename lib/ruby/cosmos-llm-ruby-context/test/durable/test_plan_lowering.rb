# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'cosmos/llm/protocols/anthropic_messages'

module Cosmos
  module Llm
    module Context
      # The context DSL lowered to a PromptPlan, then to client messages.
      class TestPlanLowering < Minitest::Test
        GOLDEN = File.expand_path('../golden', __dir__)

        def context
          Context.build do
            block :system, 'You are a coding agent.', cache: true
            filesystem(cache: :ephemeral) do
              file 'README.md', content: '# Demo'
              directory 'src' do
                file 'main.rb', content: 'puts "hi"'
                file 'empty.rb'
                file 'big.txt', content: 'x' * 40
              end
            end
            block :guidelines, 'Run the tests before you commit.'
            block :memory, 'The user prefers two-space indents.', kind: :memory
            block :user, 'Fix the failing test.'
          end
        end

        def golden = JSON.parse(File.read(File.join(GOLDEN, 'context_plan.json')))

        def test_golden_plan_for_system_text_a_file_tree_and_cache_markers
          plan = context.to_plan(inline_limit: 32)

          assert_equal golden, plan.to_h
          assert_equal plan, PromptPlan.from_h(golden)
          assert_equal [0, 1], plan.cache_breakpoints
        end

        def test_to_messages_lowers_to_anthropic_with_cache_control_on_the_marked_blocks
          msgs = context.to_messages(inline_limit: 32)

          assert(msgs.all?(Cosmos::Llm::Message))
          assert_equal %i[system user], msgs.map(&:role)
          wire = Cosmos::Llm::Protocols::AnthropicMessages.render(msgs)
          marked = wire['system'].map { |b| b.key?('cache_control') }

          assert_equal [true, true, false, false], marked
          assert_equal({ 'type' => 'ephemeral' }, wire['system'][0]['cache_control'])
          assert_equal [{ 'role' => 'user', 'content' => 'Fix the failing test.' }], wire['messages']
        end

        def test_without_cache_markers_the_anthropic_system_is_the_plan_text
          ctx = Context.build do
            block :system, 'Base.'
            block :notes, 'Some notes.'
          end
          wire = Cosmos::Llm::Protocols::AnthropicMessages.render(ctx.to_messages)

          assert_equal ctx.to_plan.render, wire['system']
          assert_equal "Base.\n\n<notes>\nSome notes.\n</notes>", wire['system']
        end

        def test_large_files_become_a_path_reference_and_a_read_hint
          text = context.to_plan(inline_limit: 32).sections[1].rendered

          assert_includes text, '<file path="/src/big.txt" bytes="40" inline="false" />'
          assert_includes text, PlanLowering::READ_HINT
          refute_includes context.to_plan.sections[1].rendered, 'inline="false"'
          refute_includes context.to_plan(inline_limit: nil).sections[1].rendered, PlanLowering::READ_HINT
        end

        def test_metadata_sets_section_fields
          ctx = Context.build do
            block :rules, 'Only in agent mode.', kind: :rule_pack, requires: ProfilePredicate.mode('agent'),
                                                 precedence: 'These win.', label: 'house-rules'
            block :reminder, 'Short answers.', kind: :reminder, position: :tail
            block :system, 'Base.'
          end
          plan = ctx.to_plan

          assert_equal %i[base rule_pack reminder], plan.sections.map(&:kind)
          assert_equal 'house-rules', plan.sections[1].label
          assert_equal "Base.\n\n<reminder>\nShort answers.\n</reminder>",
                       plan.prepare(RunProfile.with_tools).render
          assert_equal 3, ctx.to_messages(profile: RunProfile.with_tools.with_mode('agent'))[0].content.size
        end

        def test_roles_and_structured_content
          ctx = Context.build do
            block :system, 'Base.'
            block :tools, { name: 'calc' }
            block :assistant, 'Earlier answer.'
            block :question, 'Next question?', role: :user
          end
          msgs = ctx.to_messages

          assert_equal %i[system assistant user], msgs.map(&:role)
          assert_equal "<tools>\n{\"name\":\"calc\"}\n</tools>", msgs[0].content[1].text
          assert_equal 'Next question?', msgs[2].text
        end

        def test_digest_of_a_context_is_stable_and_names_the_changed_file
          before = context.to_plan.ordered.digest
          changed = Context.build do
            block :system, 'You are a coding agent.', cache: true
            filesystem { file 'README.md', content: '# Changed' }
          end

          assert_predicate context.to_plan.ordered.digest.diff(before), :hit?
          drift = changed.to_plan.ordered.digest.diff(before)

          assert_equal([[:environment, 'filesystem', :changed]], drift.changed.select { |c| c.kind == :environment }
                                                                      .map { |c| [c.kind, c.label, c.change] })
        end

        def test_an_empty_context_lowers_to_no_messages
          assert_empty Context.build.to_plan.sections
          assert_empty Context.build.to_messages
        end

        def test_existing_string_renderers_are_unchanged
          assert_includes context.render(:anthropic), '<file path="/src/main.rb">'
        end
      end
    end
  end
end
