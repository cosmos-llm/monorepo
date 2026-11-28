# frozen_string_literal: true

require 'cosmos/llm/tool'
require 'cosmos/llm/context'

module Cosmos
  module Llm
    module Tool
      module Preset
        # The +load_skill+ tool over one +Context::SkillSet+ (Rust's
        # +load_skill_tool+).
        #
        # The model passes +skill+ (an id from the index; a deprecated id
        # forwards, with a +warning+) and optionally +file+, one of the
        # skill's side files. Without +file+ it gets the lowered skill text
        # (pre-flight line, preamble, body); with it, the file, up to 256 KiB.
        # Ids and files are checked against the set, so a path from the model
        # is read only when the loader already listed it: absolute paths,
        # +..+ and symlinks out of the folder never are.
        #
        # The tool takes the set, never a path, so the index in the prompt
        # and what the tool can load come from one value.
        #
        # @example
        #   set = Context::SkillRegistry.standard(project_dir: '.cosmos').load(workspace: Dir.pwd).set
        #   tool = Preset.load_skill(set)
        #   tool.call(skill: 'deck') # => { skill: "deck", description: "...", content: "..." }
        class LoadSkill < Base
          tool_name Context::Skills::LOAD_SKILL_TOOL
          effect :read_only
          idempotent
          string :skill, required: true, description: 'The skill id, as listed in the index'
          string :file, description: 'A side file of the skill, relative to its folder. Omit for the instructions.'

          rescue_from Context::SkillError, with: :refuse

          # @return [Context::SkillSet]
          attr_reader :skills

          # @param skills [Context::SkillSet]
          def initialize(skills)
            super()
            @skills = skills
            description("Read a skill's instructions in full, or one of its side files. " \
                        "Skills: #{skills.ids.join(', ')}. The index in the system prompt says what each is for.")
          end

          # @return [Hash]
          def execute(skill:, file: nil)
            found = skills.resolve(skill)
            out = { skill: found.skill.id, description: found.skill.description }.merge(read(found.skill, file))
            out[:warning] = found.deprecated.to_s if found.deprecated
            out
          end

          # Offers +skills+ to a +Cosmos::Llm::Chat+: the index goes into the
          # system prompt of every request (+Chat#with_extra_instructions+,
          # so it is neither a message nor saved with the chat), and the
          # +load_skill+ tool is added. An empty set adds neither and removes
          # an index added before; a +load_skill+ tool offered before stays.
          #
          # @param chat [Cosmos::Llm::Chat]
          # @param skills [Context::SkillSet]
          # @param only [Array<String, Symbol>, nil] offer just these skills
          #   ({Context::SkillSet#only})
          # @return [Cosmos::Llm::Chat]
          # @example
          #   loaded = Context::SkillRegistry.standard(project_dir: '.cosmos').load(workspace: Dir.pwd)
          #   Preset.with_skills(chat, loaded.set, only: %w[invoices pdf])
          def self.offer(chat, skills, only: nil)
            skills = skills.only(*only) if only
            return chat.with_extra_instructions(:skills, nil) if skills.empty?

            index = skills.lower(Context::RunProfile.with_tools).map(&:rendered).join("\n\n")
            chat.with_extra_instructions(:skills, index).with_tool(new(skills))
          end

          private

          def read(spec, file)
            return { content: skills.lowered(spec) } if file.to_s.empty?

            { file: file, content: skills.read_side_file(spec, file) }
          end

          def refuse(error)
            { error: error.message }
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
