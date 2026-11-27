# frozen_string_literal: true

require 'cosmos/llm/tool'
require_relative 'workspace'

# Cosmos LLM Tool Preset Module
#
# This module provides pre-defined tools for LLM applications, including
# file system operations like listing files with glob pattern support.
module Cosmos
  module Llm
    module Tool
      # Preset tools for common LLM operations
      module Preset
        # List files preset tool
        #
        # Lists the files in the workspace with their root-relative paths
        # (the paths +read+ takes) and metadata, optionally filtered by a glob
        # with the same syntax as the +glob+ tool ({Preset.path_matcher}).
        #
        # @example Using the list tool
        #   tool = Cosmos::Llm::Tool::Preset.list(filesystem)
        #   result = tool.call()
        #
        # @param filesystem [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
        #   what to list, coerced with {Workspace.for}
        # @return [Cosmos::Llm::Tool::Definition] A list files tool
        def self.list(filesystem)
          workspace = Workspace.for(filesystem)
          Cosmos::Llm::Tool.define(:list, register: false) do
            description 'List all files in the virtual filesystem with their paths and metadata'
            effect :read_only

            parameter :pattern,
                      type: :string,
                      required: false,
                      description: 'Optional glob pattern to filter files (e.g., "*.rb", "src/**/*.js")'

            execute { |params| workspace.deliver(:list, Preset::List.run(workspace, params[:pattern])) }
          end
        end

        # The list tool's implementation.
        # @api private
        module List
          # @param workspace [Workspace]
          # @param pattern [String, nil]
          # @return [Hash]
          def self.run(workspace, pattern)
            entries = workspace.entries(pattern)
            if pattern
              matcher = Preset.path_matcher(pattern)
              entries = entries.select { |entry| matcher.call(entry[:path]) }
            end
            files = entries.map { |entry| describe(entry) }
            { success: true, files: files, count: files.length, pattern: pattern }
          rescue StandardError => e
            { success: false, error: e.message }
          end

          # @api private
          def self.describe(entry)
            file = entry[:file]
            { path: entry[:path], name: file.name, size: file.content&.bytesize || 0, attributes: file.attributes }
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
