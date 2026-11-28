# frozen_string_literal: true

require 'cosmos/llm/evaluate'

module Cosmos
  module Llm
    # Active rule entries as a self-check rubric (see {Memory.rubric_from_snapshot}).
    module Memory
      # The label the rubric section carries in digests and drift reports.
      RUBRIC_LABEL = 'rubric'

      class << self
        # The active +rule+ entries of +snapshot+, in index order, as a
        # +Cosmos::Llm::Evaluate::Rubric+ (the Rust +rubric_from_snapshot+).
        #
        # A verified rule in memory is something the model should check its
        # own output against. Each rule's id is the entry id and its
        # assertion is the entry name. Its check is the body's +Check:+ line
        # when there is one (a leading +-+ or +*+ is allowed), else the
        # description, else the body.
        #
        # @param snapshot [MemorySnapshot]
        # @return [Cosmos::Llm::Evaluate::Rubric]
        # @example
        #   rule = MemoryEntry.create(:rule, 'No lorem ipsum', "Applies to all pages.\nCheck: no placeholder text.")
        #   snapshot = MemorySnapshot.new(entries: [rule], index: MemoryIndex.new(active: [rule.id]))
        #   Memory.rubric_from_snapshot(snapshot).rules[0].check  # => "no placeholder text."
        def rubric_from_snapshot(snapshot)
          rules = snapshot.active.select { |e| e.kind == :rule }.map do |entry|
            Cosmos::Llm::Evaluate::RubricRule.new(id: entry.id, assertion: Text.trim(entry.name),
                                                  check: rubric_check(entry))
          end
          Cosmos::Llm::Evaluate::Rubric.new(rules: rules)
        end

        # +rubric+ as a +rule_pack+ prompt section at the tail of the plan,
        # with +conversation+ stability and the label {RUBRIC_LABEL}, or nil
        # for an empty rubric (the Rust +rubric_section+). The checker that
        # audits the model's scorecard is
        # +Cosmos::Llm::Evaluate::RubricCoverage.check_output+.
        #
        # @param rubric [Cosmos::Llm::Evaluate::Rubric]
        # @return [Cosmos::Llm::Context::PromptSection, nil]
        def rubric_section(rubric)
          text = rubric.prompt_text
          return nil if text.empty?

          Cosmos::Llm::Context::PromptSection.text(:rule_pack, text, stability: :conversation, position: :tail,
                                                                     label: RUBRIC_LABEL)
        end

        private

        def rubric_check(entry)
          line = Text.lines(entry.body).lazy.filter_map do |l|
            l = Text.trim_start(Text.trim(l).sub(/\A[-*]+/, ''))
            prefix = %w[Check: check:].find { |p| l.start_with?(p) }
            Text.trim(l.delete_prefix(prefix)) if prefix
          end.first
          return line if line && !line.empty?
          return Text.trim(entry.description) unless Text.trim(entry.description).empty?

          Text.trim(entry.body)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
