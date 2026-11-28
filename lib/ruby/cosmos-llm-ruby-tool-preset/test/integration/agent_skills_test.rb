# frozen_string_literal: true

require_relative 'integration_helper'
require 'tmpdir'
require 'fileutils'
require 'cosmos/llm/context'

module PresetIntegration
  # The skills macro of Cosmos::Llm::Agent, through Preset.with_skills (1075).
  class AgentSkillsTest < Minitest::Test
    def setup
      @base = Dir.mktmpdir('skills')
      { 'deck' => 'Slide decks', 'pdf' => 'Fill PDF forms' }.each do |id, description|
        FileUtils.mkdir_p(File.join(@base, id))
        File.write(File.join(@base, id, 'SKILL.md'), "---\ndescription: #{description}\n---\nBody.\n")
      end
      @set = Cosmos::Llm::Context::SkillRegistry.new.with_root(@base, :project).load(workspace: @base).set
    end

    def teardown
      FileUtils.rm_rf(@base)
    end

    def test_an_agent_declares_its_skills
      set = @set
      agent = Class.new(Cosmos::Llm::Agent) do
        agent_name 'designer'
        model 'gpt-4o', provider: :openai
        instructions 'Be terse.'
        skills(only: [:deck]) { set }
      end.new(client: Cosmos::Llm.new(:openai, api_key: 'sk-test'))

      assert_equal(['load_skill'], agent.tools.map { |t| t['name'] })
      assert_includes agent.system_prompt, "Be terse.\n\nCatalog \"skills\":\n- deck: Slide decks"
      refute_includes agent.system_prompt, 'pdf'
    end
  end
end
