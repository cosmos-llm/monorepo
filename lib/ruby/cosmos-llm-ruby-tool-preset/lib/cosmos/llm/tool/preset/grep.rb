# frozen_string_literal: true

require 'cosmos/llm/tool'
require_relative 'workspace'

module Cosmos
  module Llm
    module Tool
      module Preset
        # Grep (search) preset tool
        #
        # Searches file contents with a regular expression. +file_pattern+
        # limits the files searched, with the same glob syntax as the +glob+
        # tool ({Preset.path_matcher}). Binary files (holding a NUL byte) are
        # skipped. A large result is spilled (see {Workspace}).
        #
        # @example Using the grep tool
        #   tool = Cosmos::Llm::Tool::Preset.grep(filesystem)
        #   result = tool.call(pattern: 'TODO', file_pattern: '*.rb')
        #
        # @param filesystem [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
        #   what to search, coerced with {Workspace.for}
        # @return [Cosmos::Llm::Tool::Definition] A grep search tool
        def self.grep(filesystem)
          workspace = Workspace.for(filesystem)
          Cosmos::Llm::Tool.define(:grep, register: false) do
            description 'Search for patterns in files using regular expressions within the virtual filesystem'
            effect :read_only

            parameter :pattern,
                      type: :string,
                      required: true,
                      description: 'The regex pattern to search for in file contents'

            parameter :file_pattern,
                      type: :string,
                      required: false,
                      description: 'File pattern to include in search (e.g., "*.rb", "*.{js,ts}")'

            execute do |params|
              workspace.deliver(:grep, Preset::Grep.run(workspace, params[:pattern], params[:file_pattern]))
            end
          end
        end

        # The grep tool's implementation.
        # @api private
        module Grep
          # @param workspace [Workspace]
          # @param pattern [String] a regular expression
          # @param file_pattern [String, nil] a glob
          # @return [Hash]
          def self.run(workspace, pattern, file_pattern)
            regex = Regexp.new(pattern)
            files = searchable(workspace, file_pattern)
            matches = files.flat_map { |entry| matches_in(entry, regex) }
            { success: true, pattern: pattern, file_pattern: file_pattern, matches: matches,
              match_count: matches.length, files_searched: files.length,
              files_with_matches: matches.map { |m| m[:file] }.uniq.length }
          rescue RegexpError => e
            { success: false, error: "Invalid regex pattern: #{e.message}", pattern: pattern }
          rescue StandardError => e
            { success: false, error: e.message, pattern: pattern }
          end

          # The text files to search: binary files and files without content
          # are skipped.
          # @api private
          def self.searchable(workspace, file_pattern)
            entries = workspace.entries(file_pattern)
            if file_pattern
              matcher = Preset.path_matcher(file_pattern)
              entries = entries.select { |entry| matcher.call(entry[:path]) }
            end
            entries.select do |entry|
              content = entry[:file].content
              content && !content.include?("\x00")
            end
          end

          # @api private
          def self.matches_in(entry, regex)
            entry[:file].content.lines.each_with_index.flat_map do |line, index|
              line.to_enum(:scan, regex).map do
                { file: entry[:path], line_number: index + 1, content: line.chomp, match: Regexp.last_match[0] }
              end
            end
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
