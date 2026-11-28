# frozen_string_literal: true

require 'json'
require_relative 'plan'
require_relative 'digest'

module Cosmos
  module Llm
    module Context
      # Lowers a {Builder} into a {PromptPlan}, and from there into client
      # messages. Included into {Builder}.
      #
      # Each DSL block becomes one section, in this order (the order the
      # Anthropic string renderer uses): blocks named +:system+, then the
      # filesystem, then every other block. Block metadata picks the section
      # fields:
      #
      # - +role:+ +:system+ (the default), +:user+ or +:assistant+. Blocks
      #   named +:user+ or +:assistant+ take that role unless it is set.
      # - +kind:+ a {Plan::SECTION_KINDS} value; +:base+ for +:system+
      #   blocks, +:instructions+ otherwise.
      # - +cache:+ +true+ (or +:ephemeral+ / +:ephemeral_long+) puts a cache
      #   breakpoint after the section.
      # - +stability:+, +position:+, +precedence:+, +requires:+, +label:+
      #   and +source:+ as on {PromptSection}. +label+ defaults to the
      #   block name.
      #
      # A system-role block other than +:system+ is wrapped in
      # +<name>...</name>+, as the Anthropic renderer wraps it. Hash and
      # array content is written as JSON.
      #
      # The filesystem becomes one +:environment+ section labelled
      # +filesystem+, with one prompt block per file. A file larger than
      # +inline_limit+ bytes is listed by path and size instead of inlined,
      # and the section ends with a hint to read it with the read tool.
      #
      # @example
      #   ctx = Cosmos::Llm::Context.build do
      #     block :system, 'You are a coding agent.', cache: true
      #     filesystem { file 'main.rb', content: 'puts 1' }
      #   end
      #   ctx.to_plan.render
      #   ctx.to_messages # => [#<data Cosmos::Llm::Message role=:system ...>]
      module PlanLowering
        # Files larger than this many bytes are referenced, not inlined.
        DEFAULT_INLINE_LIMIT = 32_768

        # The hint added when a file is referenced instead of inlined.
        READ_HINT = 'Files marked inline="false" are too large to include here; ' \
                    'read them with the read tool when you need them.'

        # Metadata keys copied onto the section as they are.
        SECTION_OPTIONS = %i[cache stability position precedence requires source].freeze

        # @param inline_limit [Integer, nil] largest file inlined, in bytes; nil for no limit
        # @return [PromptPlan] the sections in DSL order (see {PlanLowering})
        def to_plan(inline_limit: DEFAULT_INLINE_LIMIT)
          system, others = blocks.partition { |b| b.type?(:system) }
          sections = system.map { |b| block_section(b) }
          fs = filesystem_section(inline_limit)
          sections << fs if fs
          sections.concat(others.map { |b| block_section(b) })
          PromptPlan.new(sections: sections)
        end

        # The context as client messages.
        #
        # @param profile [RunProfile, nil] when given, sections whose
        #   +requires+ does not hold are dropped ({PromptPlan#prepare});
        #   either way the plan is put in cache order first
        # @param inline_limit [Integer, nil] as {#to_plan}
        # @return [Array<Cosmos::Llm::Message>]
        def to_messages(profile: nil, inline_limit: DEFAULT_INLINE_LIMIT)
          plan = to_plan(inline_limit: inline_limit)
          (profile ? plan.prepare(profile) : plan.ordered).to_messages
        end

        private

        def block_section(block)
          meta = block.metadata.transform_keys(&:to_sym)
          role = (meta[:role] || (%i[user assistant].include?(block.name) ? block.name : :system)).to_sym
          kind = meta[:kind] || (block.type?(:system) ? :base : :instructions)
          text = content_text(block.content)
          text = "<#{block.name}>\n#{text}\n</#{block.name}>" if role == :system && !block.type?(:system)
          PromptSection.text(kind, text, label: meta[:label] || block.name.to_s, role: role,
                                         **meta.slice(*SECTION_OPTIONS))
        end

        def content_text(content)
          case content
          when Hash, Array then JSON.generate(content)
          else content.to_s
          end
        end

        def filesystem_section(inline_limit)
          return nil unless root_filesystem

          files = []
          collect_files(root_filesystem, '', files)
          return nil if files.empty?

          referenced = false
          content = files.map do |path, file|
            text = file.content.to_s
            if text.empty?
              "<file path=\"#{path}\" />"
            elsif inline_limit && text.bytesize > inline_limit
              referenced = true
              "<file path=\"#{path}\" bytes=\"#{text.bytesize}\" inline=\"false\" />"
            else
              "<file path=\"#{path}\">\n#{text}\n</file>"
            end
          end
          content << READ_HINT if referenced
          content = ['<filesystem>', *content, '</filesystem>'].map { |t| PromptBlock.text(t) }
          options = { stability: :session, label: 'filesystem' }
                    .merge((@filesystem_options || {}).slice(*SECTION_OPTIONS, :label))
          PromptSection.new(kind: :environment, content: content, **options)
        end

        # Paths as the Anthropic renderer writes them: the root +/+ adds no
        # segment.
        def collect_files(dir, prefix, out)
          here = if prefix.empty?
                   dir.name == '/' ? '' : "/#{dir.name}"
                 else
                   "#{prefix}/#{dir.name}"
                 end
          dir.files.each { |f| out << ["#{here}/#{f.name}", f] }
          dir.children.each { |child| collect_files(child, here, out) }
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
