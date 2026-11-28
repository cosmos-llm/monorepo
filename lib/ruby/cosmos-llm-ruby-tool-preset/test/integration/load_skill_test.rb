# frozen_string_literal: true

require_relative 'integration_helper'
require 'tmpdir'
require 'fileutils'
require 'cosmos/llm/test_helper'
require 'cosmos/llm/context'

module PresetIntegration
  # load_skill and Preset.with_skills over skill folders on disk (1073, 1105).
  class LoadSkillTest < Minitest::Test
    include Helpers
    include Cosmos::Llm::TestHelper

    Context = Cosmos::Llm::Context

    def setup
      @base = Dir.mktmpdir('skills')
      write 'builtin/deck/SKILL.md', "---\ndescription: Slide decks\naliases: [slides]\n---\nUse 16:9.\n"
      write 'project/pdf/SKILL.md', "---\nname: pdf\ndescription: Fill PDF forms\n---\nRead `forms.md` first.\n"
      write 'project/pdf/forms.md', 'Field names are case-sensitive.'
      write 'secret.txt', 'do not read'
      @set = Context::SkillRegistry.new
                                   .with_root(File.join(@base, 'project'), :project)
                                   .with_root(File.join(@base, 'builtin'), :builtin)
                                   .load(workspace: @base).set
      @tool = Preset.load_skill(@set)
    end

    def teardown
      FileUtils.remove_entry(@base)
    end

    def write(rel, text)
      path = File.join(@base, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end

    def test_the_tool_is_read_only_and_lists_the_ids
      assert_equal :load_skill, @tool.name
      assert_equal :read_only, @tool.spec.effect
      assert_includes @tool.description, 'Skills: deck, pdf.'
      assert_equal %i[skill file], @tool.spec.parameters.map(&:name)
    end

    def test_loading_a_skill_returns_its_lowered_text
      outcome, body = run_tool(@tool, skill: 'pdf')
      refute outcome.is_error
      assert_equal ['pdf', 'Fill PDF forms'], body.values_at('skill', 'description')
      assert body['content'].start_with?('Pre-flight (do this before any other tool): Read project/pdf/forms.md.')
      assert body['content'].end_with?("Read `forms.md` first.\n")
      refute body.key?('warning')
    end

    def test_a_deprecated_id_forwards_with_a_warning
      _, body = run_tool(@tool, skill: 'slides')
      assert_equal 'deck', body['skill']
      assert_equal "Use 16:9.\n", body['content']
      assert_equal 'skill "slides" was renamed to "deck"; use the new id', body['warning']
    end

    def test_a_side_file_is_read_and_paths_outside_the_folder_are_refused
      _, body = run_tool(@tool, skill: 'pdf', file: 'forms.md')
      assert_equal ['forms.md', 'Field names are case-sensitive.'], body.values_at('file', 'content')

      ['../../etc/passwd', '../secret.txt', '/etc/passwd', 'SKILL.md'].each do |bad|
        outcome, body = run_tool(@tool, skill: 'pdf', file: bad)
        assert outcome.is_error, bad
        assert_includes body['error'], 'its files: forms.md', bad
      end
    end

    def test_an_unknown_skill_lists_the_valid_ids
      outcome, body = run_tool(@tool, skill: 'nope')
      assert outcome.is_error
      assert_equal 'no skill "nope"; valid ids: deck, pdf', body['error']
    end

    def skill_chat
      chat = Cosmos::Llm::Chat.new(provider: :openai, model: 'gpt-4o', api_key: 'sk-test')
      Preset.with_skills(chat.with_instructions('Be terse.'), @set)
    end

    def test_with_skills_puts_the_index_in_every_request
      script = stub_replies tool_call(:load_skill, skill: 'deck'), 'Done.'
      chat = skill_chat
      chat.ask('Make a deck.')

      head = "Be terse.\n\nCatalog \"skills\":\n- deck: Slide decks\n"
      firsts = script.requests.map { |r| r.messages.first }
      assert_equal 2, firsts.length
      assert(firsts.all? { |m| m.role == :system && m.text.start_with?(head) })
    end

    def test_with_skills_runs_load_skill_in_the_chat
      stub_replies tool_call(:load_skill, skill: 'deck'), 'Done.'
      chat = skill_chat
      chat.ask('Make a deck.')
      assert_includes chat.messages[2].text, 'Use 16:9.', 'the tool result'
    end

    def test_with_skills_keeps_the_index_out_of_the_messages_and_the_saved_chat
      stub_replies tool_call(:load_skill, skill: 'deck'), 'Done.'
      chat = skill_chat
      chat.ask('Make a deck.')

      assert_equal(['load_skill'], chat.tools.map { |t| t['name'] })
      refute(chat.messages.any? { |m| m.text.include?('Catalog "skills"') })
      refute_includes chat.to_json, 'Catalog'
    end

    def test_with_skills_only_offers_the_named_skills
      chat = Cosmos::Llm::Chat.new(provider: :openai, model: 'gpt-4o', api_key: 'sk-test')
      Preset.with_skills(chat, @set, only: [:slides])
      assert_includes chat.system_prompt, '- deck: Slide decks'
      refute_includes chat.system_prompt, 'pdf'

      Preset.with_skills(chat, Context::SkillSet.new)
      assert_nil chat.system_prompt
    end
  end
end
