# frozen_string_literal: true

require 'cosmos/llm/tool'
require_relative 'preset/version'

module Cosmos
  module Llm
    module Tool
      # Pre-defined tools for cosmos-llm-tool
      #
      # This module provides a collection of ready-to-use, pre-defined tools that can be
      # easily integrated into LLM applications. Tools include file operations, search,
      # and web fetching capabilities, all designed to work with the virtual filesystem
      # for secure, sandboxed execution.
      #
      # ## Available Presets
      #
      # ### File Tools (take a filesystem, a store or a {Workspace})
      # - **read**: Read a page of a file as numbered lines (records it as read)
      # - **write**: Create or replace a file in the store (an existing file must be read first)
      # - **edit**: Exact-match replacement, or several edits applied all or nothing
      # - **list**: List all files with optional pattern filtering
      # - **glob**: Find files matching glob patterns
      # - **grep**: Search for patterns using regex
      # - **jq**: Query and transform JSON data (optional filesystem for file reading)
      #
      # ### Sandboxed Tools
      # - **exec**: Run a shell command over a workspace in a sandbox (gVisor by
      #   default, or Bubblewrap); its changes are written back to the store
      # - **run_code**: Run a Ruby, Python, shell or JavaScript snippet in a
      #   fresh sandboxed directory; written files come back with the output
      #
      # Both run under a {SandboxPolicy} (readable and writable paths, network,
      # timeout, env) and can offer wider ones per call with +escalate_to:+;
      # each escalated call needs its own single-use approval ({Escalation}).
      # They never fall back to running unsandboxed ({Sandbox}).
      #
      # ### External Tools (no filesystem required)
      # - **webfetch**: Fetch content from URLs with format conversion; the
      #   page comes back as untrusted content, under the egress policy
      # - **web_search**: Search the web through a search provider
      #   ({Preset.web_search}, {TavilyProvider}); results are untrusted content
      #
      # ### Skills (take a +Context::SkillSet+)
      # - **load_skill**: Read a skill's instructions or one of its listed side
      #   files; {Preset.with_skills} also puts the skill index in a chat's
      #   system prompt
      #
      # ### Catalogs (take +Context::Catalog+s)
      # - **catalog_fetch**: Read one catalog entry by id; only the entry's own
      #   body ref is read. {Preset.with_catalogs} also puts the index in a
      #   chat's system prompt
      #
      # ## Basic Usage
      #
      # ```ruby
      # require 'cosmos/llm/tool/preset'
      # require 'cosmos/llm/virtual_filesystem'
      #
      # # Create a virtual filesystem
      # fs = Cosmos::Llm::VirtualFilesystem::Filesystem.new('project') do
      #   directory 'src' do
      #     file 'main.rb', content: 'puts "Hello World"'
      #     file 'helper.rb', content: 'def help; end'
      #   end
      #   file 'README.md', content: '# My Project'
      # end
      #
      # # Create preset tools
      # read_tool = Cosmos::Llm::Tool::Preset.read(fs)
      # grep_tool = Cosmos::Llm::Tool::Preset.grep(fs)
      # webfetch_tool = Cosmos::Llm::Tool::Preset.webfetch
      #
      # # Use the tools
      # result = read_tool.call(file_path: 'src/main.rb')
      # puts result[:content]
      #
      # search_result = grep_tool.call(pattern: 'def', file_pattern: '*.rb')
      # puts search_result[:matches]
      #
      # web_result = webfetch_tool.call(url: 'https://example.com', format: 'markdown')
      # puts web_result[:content]
      # ```
      #
      # ## Using with LLM Providers
      #
      # ```ruby
      # # Generate schemas for Anthropic
      # tools_for_anthropic = [
      #   read_tool.to_anthropic_schema,
      #   grep_tool.to_anthropic_schema,
      #   webfetch_tool.to_anthropic_schema
      # ]
      #
      # # Generate schemas for OpenAI
      # tools_for_openai = [
      #   read_tool.to_openai_schema,
      #   grep_tool.to_openai_schema,
      #   webfetch_tool.to_openai_schema
      # ]
      # ```
      #
      # ## Sharing one workspace
      #
      # The file tools read and write a {Workspace}: a
      # {VirtualFilesystem::Store}, the read stamps behind the
      # read-before-write guard, and the limits for spilling large results.
      # Tools built from the same filesystem object share one, so
      # +Preset.read(fs)+ and +Preset.edit(fs)+ work together. The store
      # never changes +fs+ itself; +Preset.workspace(fs).filesystem+ is the
      # tree after the model's writes.
      #
      # ```ruby
      # ws = Cosmos::Llm::Tool::Preset.workspace(fs, inline_limit: 20_000)
      # tools = Cosmos::Llm::Tool::Preset.file_tools(ws) # read write edit list glob grep
      # ```
      #
      # @see Cosmos::Llm::Tool::Definition
      # @see Cosmos::Llm::VirtualFilesystem::Filesystem
      module Preset
        autoload :Read,         'cosmos/llm/tool/preset/read'
        autoload :Write,        'cosmos/llm/tool/preset/write'
        autoload :List,         'cosmos/llm/tool/preset/list'
        autoload :Glob,         'cosmos/llm/tool/preset/glob'
        autoload :Grep,         'cosmos/llm/tool/preset/grep'
        autoload :Jq,           'cosmos/llm/tool/preset/jq'
        autoload :Webfetch,     'cosmos/llm/tool/preset/webfetch'
        autoload :Diff,         'cosmos/llm/tool/preset/diff'
        autoload :Patch,        'cosmos/llm/tool/preset/patch'
        autoload :ExecContainer, 'cosmos/llm/tool/preset/exec_container'
        autoload :RunChanges,   'cosmos/llm/tool/preset/exec_container'
        autoload :Exec,         'cosmos/llm/tool/preset/exec'
        autoload :Attachments,  'cosmos/llm/tool/preset/exec'
        autoload :SandboxPolicy, 'cosmos/llm/tool/preset/sandbox_policy'
        autoload :SandboxNetwork, 'cosmos/llm/tool/preset/sandbox_network'
        autoload :Sandbox,      'cosmos/llm/tool/preset/sandbox'
        autoload :Escalation,   'cosmos/llm/tool/preset/escalation'
        autoload :RunCode,      'cosmos/llm/tool/preset/run_code'
        autoload :PackageCache, 'cosmos/llm/tool/preset/package_cache'
        autoload :Edit,         'cosmos/llm/tool/preset/edit'
        autoload :Workspace,    'cosmos/llm/tool/preset/workspace'
        autoload :FileTracker,  'cosmos/llm/tool/preset/file_tracker'
        autoload :LoadSkill,    'cosmos/llm/tool/preset/load_skill'
        autoload :CatalogFetch, 'cosmos/llm/tool/preset/catalog_fetch'

        # A {Workspace} over +source+, for sharing between tools.
        #
        # @param source [VirtualFilesystem::Store, VirtualFilesystem::Filesystem, String]
        # @param options [Hash] see {Workspace#initialize}
        # @return [Workspace]
        def self.workspace(source = VirtualFilesystem::Store::Memory.new, **options)
          Workspace.new(source, **options)
        end

        # The file tools (+read+, +write+, +edit+, +list+, +glob+, +grep+)
        # over one workspace.
        #
        # @param source [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
        # @return [Array<Cosmos::Llm::Tool::Definition>]
        def self.file_tools(source)
          workspace = Workspace.for(source)
          %i[read write edit list glob grep].map { |name| public_send(name, workspace) }
        end

        # The +load_skill+ tool over +skills+ (see {LoadSkill}).
        #
        # @param skills [Cosmos::Llm::Context::SkillSet]
        # @return [LoadSkill]
        def self.load_skill(skills)
          LoadSkill.new(skills)
        end

        # Offers +skills+ to a chat: the index in its system prompt and the
        # +load_skill+ tool (see {LoadSkill.offer}).
        #
        # @return [Cosmos::Llm::Chat]
        def self.with_skills(chat, skills, only: nil)
          LoadSkill.offer(chat, skills, only: only)
        end

        # The +catalog_fetch+ tool over +catalogs+ (see {CatalogFetch}).
        #
        # @param catalogs [Array<Cosmos::Llm::Context::Catalog>, Cosmos::Llm::Context::Catalog]
        # @param bodies [Object] where non-inline bodies are read from
        # @return [CatalogFetch]
        def self.catalog_fetch(catalogs, bodies: nil)
          CatalogFetch.new(catalogs, bodies: bodies)
        end

        # Offers +catalogs+ to a chat: their index in its system prompt and
        # the +catalog_fetch+ tool (see {CatalogFetch.offer}).
        #
        # @return [Cosmos::Llm::Chat]
        def self.with_catalogs(chat, catalogs, bodies: nil)
          CatalogFetch.offer(chat, catalogs, bodies: bodies)
        end
      end
    end
  end
end

# Require all preset files
require_relative 'preset/workspace'
require_relative 'preset/read'
require_relative 'preset/write'
require_relative 'preset/edit'
require_relative 'preset/list'
require_relative 'preset/glob'
require_relative 'preset/grep'
require_relative 'preset/jq'
require_relative 'preset/webfetch'
require_relative 'preset/web_search'
require_relative 'preset/tavily'
require_relative 'preset/diff'
require_relative 'preset/patch'
require_relative 'preset/exec'
require_relative 'preset/run_code'
# preset/load_skill and preset/catalog_fetch are autoloaded: they need
# cosmos-llm-context and the real Tool::Base, so they load only when used.

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
