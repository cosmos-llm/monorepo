# frozen_string_literal: true

require 'cosmos/llm/context'

module Cosmos
  module Llm
    # Active entries rendered into a prompt section. See {Cosmos::Llm::Memory}.
    module Memory
      # The label the rendered section carries in digests and drift reports.
      SECTION_LABEL = 'memory'

      # The heading each bucket renders under.
      HEADINGS = { profile: 'Profile', user: 'User', feedback: 'Feedback', project: 'Project',
                   reference: 'Reference', rule: 'Verified rules' }.freeze

      # How active memory is rendered (the Rust +RenderOptions+).
      #
      # +order+ lists the buckets in order. A kind left out is not rendered.
      # It defaults to {KINDS}: the profile first, rules last.
      #
      # Serde shape: +{"order": ["profile", "feedback", "rule"]}+.
      RenderOptions = Data.define(:order) do
        def initialize(order: KINDS)
          super(order: order.map { |k| Memory.fetch_kind(k) }.freeze)
        end

        # @return [Hash] the Rust serde shape
        def to_h = { 'order' => order.map(&:to_s) }

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)

        # @param hash [Hash]
        # @return [RenderOptions]
        def self.from_h(hash)
          order = hash.transform_keys(&:to_s)['order']
          order.nil? ? new : new(order: order)
        end
      end

      class << self
        # The active entries of +snapshot+ as markdown, or an empty string
        # when none would render.
        #
        # Within a bucket, entries keep index order. The profile renders its
        # body lines under +### Profile+; every other bucket renders
        # +- **name** — description+ with the body indented below; rules go
        # under +### Verified rules+ so a checker can read them as a rubric.
        #
        # @param snapshot [MemorySnapshot]
        # @param options [RenderOptions]
        # @return [String]
        def render_text(snapshot, options = RenderOptions.new)
          active = snapshot.active
          parts = options.order.filter_map do |kind|
            bucket = active.select { |e| e.kind == kind }
            next if bucket.empty?

            out = ["### #{HEADINGS.fetch(kind)}"]
            bucket.each { |e| out.concat(entry_lines(e)) }
            out.join("\n") if out.length > 1
          end
          parts.join("\n\n")
        end

        # The active entries of +snapshot+ as a +memory+ section of the
        # context gem's +PromptPlan+, with +conversation+ stability and the
        # label {SECTION_LABEL}, or nil when nothing would render.
        #
        # @param snapshot [MemorySnapshot]
        # @param options [RenderOptions]
        # @return [Cosmos::Llm::Context::PromptSection, nil]
        def render_section(snapshot, options = RenderOptions.new)
          text = render_text(snapshot, options)
          return nil if text.empty?

          Cosmos::Llm::Context::PromptSection.text(:memory, text, stability: :conversation, label: SECTION_LABEL)
        end

        private

        def entry_lines(entry)
          if entry.kind == :profile
            return Text.lines(entry.body).reject { |l| Text.trim(l).empty? }.map { |l| Text.trim_end(l) }
          end

          desc = Text.trim(entry.description)
          desc = '(no description)' if desc.empty?
          ["- **#{Text.trim(entry.name)}** — #{desc}"] +
            Text.lines(Text.trim(entry.body)).map { |l| Text.trim_end("  #{l}") }
        end
      end
    end
  end
end
