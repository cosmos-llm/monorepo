# frozen_string_literal: true

require 'json'

require_relative 'memory/version'
require_relative 'memory/data_files'
require_relative 'memory/errors'
require_relative 'memory/text'
require_relative 'memory/front_matter'
require_relative 'memory/entry'
require_relative 'memory/index'
require_relative 'memory/profile'
require_relative 'memory/render'
require_relative 'memory/store'
require_relative 'memory/files'
require_relative 'memory/markdown_store'
require_relative 'memory/extract'
require_relative 'memory/rubric'
require_relative 'memory/proposal'
require_relative 'memory/distill'
require_relative 'memory/connector'

module Cosmos
  module Llm
    # Facts that persist across conversations, kept as markdown files a user
    # can read and edit. The Ruby half of the Rust crate
    # +cosmos-llm-memory+ ({RUST_CRATE_DIR}): the same IRs, serde shapes and
    # on-disk layout, so a folder written by one reads the same in the other.
    #
    # - A {MemoryEntry} is one fact: a name, a one-line description, a kind
    #   ({KINDS}), an optional source ({SOURCES}), and a markdown body. On
    #   disk it is +<id>.md+ with front matter.
    # - +MEMORY.md+ is the index, and the index is the on/off switch: only
    #   entries linked from it (+- [Name](id.md) — description+) are
    #   rendered. Deleting the line turns a fact off and keeps its file.
    #   {MemoryIndex} is the parsed list of active ids.
    # - {MarkdownStore} implements {MemoryStore} over a directory
    #   ({DirFiles}) or the virtual filesystem ({VfsFiles}), in the layout
    #   Claude Code memory folders use.
    # - {MemoryStore#render} turns active memory into a
    #   +Cosmos::Llm::Context::PromptSection+ of kind +memory+ and stability
    #   +conversation+, ready for a +PromptPlan+.
    # - {MemoryConfig} reads memory by default and does not let extractors
    #   write it unless +write+ is turned on.
    # - {Extract::Extractor} proposes (or writes) entries from a chat turn
    #   through a +cosmos-llm-predict+ signature, with a cap,
    #   de-duplication, and a turn key recorded only after success.
    # - {Distill::RuleDistiller} drafts verified rules from feedback notes
    #   (a heuristic pass always, a model pass when it can) and hands them
    #   out as evaluate proposals; {Memory.apply_proposal} writes the
    #   approved ones.
    # - {Connector::Explore} reads read-only MCP tools under a budget, and
    #   {Connector::ConnectorMemory} extracts entries from what it read.
    #
    # @example
    #   store = Cosmos::Llm::Memory::MarkdownStore.in_memory('memory')
    #   store.merge_profile('Role' => 'designer', 'Domain' => 'fintech')
    #   store.merge_profile('role' => 'engineer')
    #   store.put(Cosmos::Llm::Memory::MemoryEntry.create(:rule, 'No lorem ipsum', 'Check: no placeholder text.'))
    #   puts store.render.rendered
    #   # ### Profile
    #   # - Role: engineer
    #   # - Domain: fintech
    #   #
    #   # ### Verified rules
    #   # - **No lorem ipsum** — (no description)
    #   #   Check: no placeholder text.
    module Memory
      # The Rust crate that owns the canonical IRs, golden files, fixtures and
      # the extraction devset ({DataFiles}).
      RUST_CRATE_DIR = DataFiles::RUST_CRATE_DIR
    end
  end
end
